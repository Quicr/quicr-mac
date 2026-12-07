// SPDX-FileCopyrightText: Copyright (c) 2026 Cisco Systems
// SPDX-License-Identifier: BSD-2-Clause

@preconcurrency import AVFoundation
import Synchronization

/// An encoded video frame, delivered by a ``VideoEncodeStage`` to each of its publications.
struct EncodedVideoFrame {
    let sample: CMSampleBuffer
    let presentationDate: Date
    /// The audio activity value to signal alongside this frame, when voice activity is in use.
    let activity: AudioActivityValue?
    /// True when publications should start a new subgroup with this frame.
    let rollSubgroup: Bool
}

/// Receives camera frames from ``device``, encodes them once, and delivers every encoded frame
/// to all of its live ``H264Publication``s.
final class VideoEncodeStage: FrameListener, Sendable {
    private struct WeakPublication {
        weak var publication: H264Publication?
    }

    private let logger = DecimusLogger(VideoEncodeStage.self)

    let config: VideoCodecConfig
    let device: AVCaptureDevice
    let queue: DispatchQueue
    var codec: VideoCodecConfig? { self.config }

    // Safe as long as encoder construction doesn't callback into here.
    private nonisolated(unsafe) var encoder: VideoEncoder!

    private let publications = Mutex<[WeakPublication]>([])
    private let stagger: Bool
    private let sharedVoiceActivity: SharedVoiceActivityState?
    private let vadRollSubgroup: Bool
    private let granularMetrics: Bool
    private let measurement: VideoEncodeMeasurement?
    private let keyFrameRequested = Atomic(false)
    private let rollSubgroup = Atomic(false)
    private let activity = Mutex<AudioActivityValue?>(nil)

    // Capture callback members.
    // These are all touched only serially from the callback, so don't need protecting.
    private nonisolated(unsafe) var startTime: Date?
    private nonisolated(unsafe) var vadTransition = VideoVADTransition()

    // Encoded frames arrive in this callback. Delivery is synchronous, so the encoder's
    // buffer stays valid for every publication.
    private let onEncodedData: VideoEncoder.EncodedCallback = { presentationDate, sample, userData in
        guard let userData = userData else {
            assert(false)
            return
        }
        let stage = Unmanaged<VideoEncodeStage>.fromOpaque(userData).takeUnretainedValue()
        let frame = EncodedVideoFrame(sample: sample,
                                      presentationDate: presentationDate,
                                      activity: stage.activity.get(),
                                      rollSubgroup: stage.rollSubgroup.exchange(false, ordering: .acquiringAndReleasing))
        for publication in stage.livePublications() {
            publication.onEncoded(frame)
        }
    }

    init(config: VideoCodecConfig,
         device: AVCaptureDevice,
         encoderFactory: VideoEncoderFactory,
         stagger: Bool,
         sharedVoiceActivity: SharedVoiceActivityState?,
         vadRollSubgroup: Bool,
         metricsSubmitter: MetricsSubmitter?,
         granularMetrics: Bool) throws {
        self.config = config
        self.device = device
        self.stagger = stagger
        self.sharedVoiceActivity = sharedVoiceActivity
        self.vadRollSubgroup = vadRollSubgroup
        self.granularMetrics = granularMetrics
        if let metricsSubmitter {
            let measurement = VideoEncodeMeasurement(config: config)
            metricsSubmitter.register(measurement: measurement)
            self.measurement = measurement
        } else {
            self.measurement = nil
        }
        self.queue = .init(label: "com.cisco.quicr.decimus.encode.\(config.width)x\(config.height)",
                           target: .global(qos: .userInteractive))
        let userData = Unmanaged.passUnretained(self).toOpaque()
        self.encoder = try encoderFactory(self.onEncodedData, userData)
    }

    /// Deliver this stage's encoded frames to the given publication for as long as it lives.
    func add(_ publication: H264Publication) {
        self.publications.withLock { $0.append(.init(publication: publication)) }
    }

    /// Make the next encoded frame a key frame.
    func requestKeyFrame() {
        self.keyFrameRequested.store(true, ordering: .releasing)
    }

    private func livePublications() -> [H264Publication] {
        self.publications.withLock { publications in
            publications.removeAll { $0.publication == nil }
            return publications.compactMap(\.publication)
        }
    }

    /// This callback fires when a video frame arrives.
    func onFrame(_ sampleBuffer: CMSampleBuffer, timestamp: Date) {
        // Only encode if someone can publish it.
        guard self.livePublications().contains(where: { $0.canPublish() }) else { return }

        // Stagger the start time by the encoded height in ms.
        if self.stagger {
            guard let startTime = self.startTime else {
                self.startTime = timestamp
                return
            }
            let interval = timestamp.timeIntervalSince(startTime)
            guard interval > TimeInterval(self.config.height) / 1000.0 else {
                self.logger.debug("Dropping due to stagger")
                return
            }
        }

        // Encode.
        do {
            try self.encoder.write(sample: sampleBuffer, timestamp: timestamp, forceKeyFrame: self.shouldForceKeyFrame())
        } catch {
            self.logger.warning("Failed to encode frame: \(error.localizedDescription)")
        }

        // Metrics.
        guard let measurement = self.measurement else { return }
        guard let buffer = sampleBuffer.imageBuffer else { return }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let pixels: UInt64 = .init(width * height)
        let date: Date? = self.granularMetrics ? timestamp : nil
        let now = Date.now
        let activityValue: UInt8? = self.granularMetrics ? self.activity.get()?.rawValue : nil
        measurement.sentPixels(sent: pixels, timestamp: date)
        if let date = date {
            // TODO: This age is probably useless.
            let age = now.timeIntervalSince(timestamp)
            measurement.age(age: age,
                            presentationTimestamp: timestamp.timeIntervalSince1970,
                            metricsTimestamp: date)
        }
        if let activityValue, let date {
            measurement.audioActivity(activityValue, timestamp: date)
        }
    }

    /// Whether the next frame should be a key frame, flagging a subgroup roll when voice activity falls.
    private func shouldForceKeyFrame() -> Bool {
        if self.keyFrameRequested.exchange(false, ordering: .acquiringAndReleasing) {
            self.logger.debug("Forcing key frame - requested")
            return true
        }

        guard let raw = self.sharedVoiceActivity?.latestActivity() else { return false }
        let result = self.vadTransition.update(raw)
        self.activity.withLock { $0 = result.value }
        if result.rollGroup {
            assert(!result.rollSubgroup)
            self.logger.debug("Forcing key frame - VAD rise")
            return true
        }
        if result.rollSubgroup && self.vadRollSubgroup {
            self.rollSubgroup.store(true, ordering: .releasing)
        }
        return false
    }
}
