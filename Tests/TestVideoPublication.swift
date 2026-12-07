// SPDX-FileCopyrightText: Copyright (c) 2023 Cisco Systems
// SPDX-License-Identifier: BSD-2-Clause

@testable import QuicR
import XCTest
import CoreMedia
import AVFoundation
import Testing

private final class MockEncoder: VideoEncoder, @unchecked Sendable {
    typealias WriteCallback = @Sendable (_ sample: CMSampleBuffer, _ timestamp: Date, _ forceKeyFrame: Bool) -> Void
    private let callback: WriteCallback
    private var encodedCallback: VideoEncoder.EncodedCallback?
    private var userData: UnsafeRawPointer?
    /// The `forceKeyFrame` value of every write, in order.
    private(set) var writes: [Bool] = []

    init(_ writeCallback: @escaping WriteCallback = { _, _, _ in }) {
        self.callback = writeCallback
    }

    func write(sample: CMSampleBuffer, timestamp: Date, forceKeyFrame: Bool) throws {
        self.writes.append(forceKeyFrame)
        self.callback(sample, timestamp, forceKeyFrame)
    }

    func setEncodedCallback(_ callback: @escaping VideoEncoder.EncodedCallback,
                            userData: UnsafeRawPointer?) {
        self.encodedCallback = callback
        self.userData = userData
    }

    func emit(_ sample: CMSampleBuffer, timestamp: Date = .now) {
        self.encodedCallback?(timestamp, sample, self.userData)
    }
}

/// Test double for ``MoQSink`` — lets tests drive status and observe publish calls.
final class MockSink: MoQSink, @unchecked Sendable {
    typealias PublishCallback = (_ groupId: UInt64, _ objectId: UInt64) -> Void
    struct Published {
        let groupId: UInt64
        let subgroupId: UInt64
        let objectId: UInt64
    }

    let fullTrackName: FullTrackName
    var mockCanPublish = false
    var onPublish: PublishCallback?
    var publishedData: Data?
    /// The status returned from ``publishObject``. Only `.ok` publishes are recorded.
    var publishStatus: QPublishObjectStatus = .ok
    private(set) var published: [Published] = []
    private var onStatus: (@Sendable (QPublishTrackHandlerStatus) -> Void)?

    private var mockStatus: QPublishTrackHandlerStatus = .notConnected
    var status: QPublishTrackHandlerStatus { self.mockStatus }
    var canPublish: Bool { self.mockCanPublish }

    init(fullTrackName: FullTrackName) {
        self.fullTrackName = fullTrackName
    }

    func setCallbacks(onStatus: @escaping @Sendable (QPublishTrackHandlerStatus) -> Void,
                      onMetrics: @escaping @Sendable (QPublishTrackMetrics) -> Void) {
        self.onStatus = onStatus
    }

    /// Deliver a status to the installed publication callback.
    func fireStatus(_ status: QPublishTrackHandlerStatus) {
        self.mockStatus = status
        self.onStatus?(status)
    }

    func publishObject(_ headers: QObjectHeaders,
                       data: Data,
                       extensions: HeaderExtensions?,
                       immutableExtensions: HeaderExtensions?,
                       streamHeaderProperties: QStreamHeaderProperties?) -> QPublishObjectStatus {
        guard self.publishStatus == .ok else { return self.publishStatus }
        self.publishedData = data
        self.published.append(.init(groupId: headers.groupId, subgroupId: headers.subgroupId, objectId: headers.objectId))
        self.onPublish?(headers.groupId, headers.objectId)
        return .ok
    }

    func endSubgroup(groupId: UInt64, subgroupId: UInt64, completed: Bool) {}
}

enum TestError: Error {
    case noCamera
}

private func makeProfile(_ namespace: String = "") -> Profile {
    Profile(qualityProfile: "",
            expiry: [1, 2],
            priorities: [1, 2],
            namespace: [namespace])
}

private func makeConfig(height: Int32) -> VideoCodecConfig {
    VideoCodecConfig(codec: .h264,
                     bitrate: 1_000_000,
                     fps: 30,
                     width: 1920,
                     height: height,
                     bitrateType: .average)
}

private func makeStage(encoder: MockEncoder,
                       height: Int32 = 1920,
                       stagger: Bool = false,
                       voiceActivity: SharedVoiceActivityState? = nil,
                       vadRollSubgroup: Bool = false) throws -> VideoEncodeStage {
    guard let device = AVCaptureDevice.systemPreferredCamera else {
        throw TestError.noCamera
    }
    return try VideoEncodeStage(config: makeConfig(height: height),
                                device: device,
                                encoderFactory: { callback, userData in
                                    encoder.setEncodedCallback(callback, userData: userData)
                                    return encoder
                                },
                                stagger: stagger,
                                sharedVoiceActivity: voiceActivity,
                                vadRollSubgroup: vadRollSubgroup,
                                metricsSubmitter: nil,
                                granularMetrics: false)
}

private func makePublication(stage: VideoEncodeStage,
                             sink: MoQSink,
                             keyFrameOnUpdate: Bool = false,
                             orientation: DecimusVideoRotation? = nil) throws -> H264Publication {
    try H264Publication(profile: makeProfile(),
                        stage: stage,
                        metricsSubmitter: nil,
                        granularMetrics: false,
                        endpointId: "",
                        relayId: "",
                        verbose: true,
                        keyFrameOnUpdate: keyFrameOnUpdate,
                        sframeContext: nil,
                        mediaInterop: false,
                        appExtensionMode: .mutable,
                        orientationProvider: { orientation },
                        sink: sink)
}

private func makeSink(canPublish: Bool = true) throws -> MockSink {
    let sink = MockSink(fullTrackName: try makeProfile().getFullTrackName())
    sink.mockCanPublish = canPublish
    return sink
}

/// An encoded frame from the test fixture, marked as IDR or not.
private func makeFrame(idr: Bool) throws -> CMSampleBuffer {
    let fixture = try TopNH264Fixture.loadFromTestBundle()
    var format: CMFormatDescription?
    let buffers = try H264Utilities().depacketize(fixture.accessUnits[0].payload,
                                                  format: &format,
                                                  seiCallback: { _ in })
    let buffer = try XCTUnwrap(buffers?.first)
    let sample = try CMSampleBuffer(dataBuffer: buffer,
                                    formatDescription: try XCTUnwrap(format),
                                    numSamples: 1,
                                    sampleTimings: [],
                                    sampleSizes: [buffer.dataLength])
    sample.sampleAttachments[0][.dependsOnOthers] = !idr
    return sample
}

/// A raw camera frame stand-in.
private func makeCameraFrame() throws -> CMSampleBuffer {
    try CMSampleBuffer(dataBuffer: nil,
                       formatDescription: nil,
                       numSamples: 1,
                       sampleTimings: [],
                       sampleSizes: [])
}

final class TestVideoPublication: XCTestCase {
    func testPublishesOrientationSEI() throws {
        let encoder = MockEncoder()
        let sink = try makeSink()
        let stage: VideoEncodeStage
        let publication: H264Publication
        do {
            stage = try makeStage(encoder: encoder)
            publication = try makePublication(stage: stage, sink: sink, orientation: .portraitUpsideDown)
        } catch TestError.noCamera {
            throw XCTSkip("Can't test without a camera")
        }

        encoder.emit(try makeFrame(idr: true))

        let published = try XCTUnwrap(sink.publishedData)
        var format: CMFormatDescription?
        var parsedOrientation: OrientationSei?
        _ = try H264Utilities().depacketize(published, format: &format) { encoded in
            parsedOrientation = try? OrientationSei.parse(encoded: encoded, data: ApplicationH264SEIs())
        }
        XCTAssertEqual(parsedOrientation?.orientation, .portraitUpsideDown)
        XCTAssertEqual(parsedOrientation?.verticalMirror, stage.device.position == .front)
        withExtendedLifetime(publication) {}
    }

    func testPublicationStartDelay() throws {
        var shouldFire = false
        let mockEncoder = MockEncoder { _, _, _ in
            guard shouldFire else {
                XCTFail("Encoder fired before stagger delay elapsed")
                return
            }
        }

        let height: Int32 = 1080
        let sink = try makeSink()
        let stage: VideoEncodeStage
        let publication: H264Publication
        do {
            stage = try makeStage(encoder: mockEncoder, height: height, stagger: true)
            publication = try makePublication(stage: stage, sink: sink)
        } catch TestError.noCamera {
            throw XCTSkip("Can't test without a camera")
        }

        let sample = try makeCameraFrame()

        // Let's make the start time, now.
        let now = Date.now
        // This one should not fire.
        stage.onFrame(sample, timestamp: now)

        // This one still should not fire.
        let advancedLessThanHeight = now.addingTimeInterval(TimeInterval(height) / 1000 / 2)
        stage.onFrame(sample, timestamp: advancedLessThanHeight)

        // This one should.
        let advancedMoreThanHeight = now.addingTimeInterval(TimeInterval(height) / 1000)
        shouldFire = true
        stage.onFrame(sample, timestamp: advancedMoreThanHeight)
        XCTAssertEqual(mockEncoder.writes.count, 1)
        withExtendedLifetime(publication) {}
    }
}

@Suite struct VideoPublicationTests {
    @Test("Only encode when canPublish is true")
    func testEncodeWithCanPublish() async throws {
        guard AVCaptureDevice.systemPreferredCamera != nil else { return }
        try await confirmation(expectedCount: 2) { confirmation in
            let encoder = MockEncoder { _, _, _ in confirmation() }
            let sink = try makeSink(canPublish: false)
            let stage = try makeStage(encoder: encoder)
            let publication = try makePublication(stage: stage, sink: sink)
            let sample = try makeCameraFrame()
            let startDate = Date.now
            // When canPublish is false, onFrame should not encode
            stage.onFrame(sample, timestamp: startDate)
            // When canPublish is true, onFrame should encode (confirmation #1)
            sink.mockCanPublish = true
            stage.onFrame(sample, timestamp: startDate)
            // Still true, should encode again (confirmation #2)
            stage.onFrame(sample, timestamp: startDate)
            withExtendedLifetime(publication) {}
        }
    }

    @Test("Keyframe on subscribe update")
    func testKeyFrameOnPublishFailure() async throws {
        try await self.testKeyFrame(.subscriptionUpdated)
    }

    @Test("Keyframe on new group")
    func testKeyFrameOnNewGroup() async throws {
        try await self.testKeyFrame(.newGroupRequested)
    }

    func testKeyFrame(_ toSet: QPublishTrackHandlerStatus) async throws {
        guard AVCaptureDevice.systemPreferredCamera != nil else { return }
        var status: QPublishTrackHandlerStatus?
        try await confirmation(expectedCount: 3) { confirmation in
            let encoder = MockEncoder { _, _, keyFrame in
                #expect(keyFrame == (status == toSet))
                confirmation()
            }
            let sink = try makeSink()
            let stage = try makeStage(encoder: encoder)
            let publication = try makePublication(stage: stage, sink: sink, keyFrameOnUpdate: true)
            let sample = try makeCameraFrame()

            // Establish the stream, so the publication isn't waiting on its first keyframe.
            encoder.emit(try makeFrame(idr: true))

            // pframe.
            status = .ok
            sink.fireStatus(status!)
            stage.onFrame(sample, timestamp: .now)

            // key frame.
            status = toSet
            sink.fireStatus(status!)
            stage.onFrame(sample, timestamp: .now)

            // pframe.
            status = .ok
            sink.fireStatus(status!)
            stage.onFrame(sample, timestamp: .now)
            withExtendedLifetime(publication) {}
        }
    }

    @Test("Two publications share one encode")
    func twoPublicationsShareOneEncode() throws {
        guard AVCaptureDevice.systemPreferredCamera != nil else { return }
        let encoder = MockEncoder()
        let stage = try makeStage(encoder: encoder)
        let sinkA = try makeSink()
        let sinkB = try makeSink()
        let pubA = try makePublication(stage: stage, sink: sinkA)
        let pubB = try makePublication(stage: stage, sink: sinkB)

        stage.onFrame(try makeCameraFrame(), timestamp: .now)
        #expect(encoder.writes.count == 1)

        encoder.emit(try makeFrame(idr: true))
        #expect(sinkA.publishedData != nil)
        #expect(sinkA.publishedData == sinkB.publishedData)
        withExtendedLifetime((pubA, pubB)) {}
    }

    @Test("Keyframe request from one publication forces a shared keyframe")
    func keyFrameRequestFromOneForcesSharedKeyFrame() throws {
        guard AVCaptureDevice.systemPreferredCamera != nil else { return }
        let encoder = MockEncoder()
        let stage = try makeStage(encoder: encoder)
        let sinkA = try makeSink()
        let sinkB = try makeSink()
        let pubA = try makePublication(stage: stage, sink: sinkA)
        let pubB = try makePublication(stage: stage, sink: sinkB)

        sinkA.fireStatus(.newGroupRequested)
        stage.onFrame(try makeCameraFrame(), timestamp: .now)
        stage.onFrame(try makeCameraFrame(), timestamp: .now)
        #expect(encoder.writes == [true, false])
        withExtendedLifetime((pubA, pubB)) {}
    }

    @Test("Resumed publication waits for an IDR")
    func resumedPublicationWaitsForIDR() throws {
        guard AVCaptureDevice.systemPreferredCamera != nil else { return }
        let encoder = MockEncoder()
        let stage = try makeStage(encoder: encoder)
        let sinkA = try makeSink()
        let sinkB = try makeSink()
        let pubA = try makePublication(stage: stage, sink: sinkA)
        let pubB = try makePublication(stage: stage, sink: sinkB)

        encoder.emit(try makeFrame(idr: true))
        #expect(sinkA.published.count == 1)
        #expect(sinkB.published.count == 1)

        sinkB.mockCanPublish = false
        encoder.emit(try makeFrame(idr: false))
        #expect(sinkA.published.count == 2)
        #expect(sinkB.published.count == 1)

        sinkB.mockCanPublish = true
        encoder.emit(try makeFrame(idr: false))
        #expect(sinkA.published.count == 3)
        #expect(sinkB.published.count == 1)
        stage.onFrame(try makeCameraFrame(), timestamp: .now)
        #expect(encoder.writes.last == true)

        encoder.emit(try makeFrame(idr: true))
        #expect(sinkB.published.count == 2)
        #expect(sinkB.published.last?.objectId == 0)
        withExtendedLifetime((pubA, pubB)) {}
    }

    @Test("A lone paused publication resumes on a keyframe")
    func pausedSinglePublicationResumesOnKeyFrame() throws {
        guard AVCaptureDevice.systemPreferredCamera != nil else { return }
        let encoder = MockEncoder()
        let stage = try makeStage(encoder: encoder)
        let sink = try makeSink()
        let publication = try makePublication(stage: stage, sink: sink)

        sink.fireStatus(.ok)
        stage.onFrame(try makeCameraFrame(), timestamp: .now)
        encoder.emit(try makeFrame(idr: true))
        stage.onFrame(try makeCameraFrame(), timestamp: .now)
        encoder.emit(try makeFrame(idr: false))
        #expect(sink.published.count == 2)

        // Paused: nothing is encoded.
        sink.mockCanPublish = false
        sink.fireStatus(.paused)
        stage.onFrame(try makeCameraFrame(), timestamp: .now)
        #expect(encoder.writes.count == 2)

        // Resumed: the next encode is a keyframe, and nothing publishes until it arrives.
        sink.mockCanPublish = true
        sink.fireStatus(.ok)
        stage.onFrame(try makeCameraFrame(), timestamp: .now)
        #expect(encoder.writes.last == true)
        encoder.emit(try makeFrame(idr: false))
        #expect(sink.published.count == 2)
        encoder.emit(try makeFrame(idr: true))
        #expect(sink.published.count == 3)
        #expect(sink.published.last?.objectId == 0)
        withExtendedLifetime(publication) {}
    }

    @Test("Publish failure requests a keyframe")
    func publishFailureRequestsKeyFrame() throws {
        guard AVCaptureDevice.systemPreferredCamera != nil else { return }
        let encoder = MockEncoder()
        let stage = try makeStage(encoder: encoder)
        let sinkA = try makeSink()
        let pubA = try makePublication(stage: stage, sink: sinkA)

        encoder.emit(try makeFrame(idr: true))
        #expect(sinkA.published.count == 1)

        sinkA.publishStatus = .internalError
        encoder.emit(try makeFrame(idr: false))
        #expect(sinkA.published.count == 1)

        sinkA.publishStatus = .ok
        stage.onFrame(try makeCameraFrame(), timestamp: .now)
        #expect(encoder.writes.last == true)

        encoder.emit(try makeFrame(idr: false))
        #expect(sinkA.published.count == 1)
        encoder.emit(try makeFrame(idr: true))
        #expect(sinkA.published.count == 2)
        #expect(sinkA.published.last?.objectId == 0)
        withExtendedLifetime(pubA) {}
    }

    @Test("VAD fall rolls the subgroup for every publication")
    func vadFallRollsSubgroupForAll() throws {
        guard AVCaptureDevice.systemPreferredCamera != nil else { return }
        let encoder = MockEncoder()
        let voiceActivity = SharedVoiceActivityState()
        let stage = try makeStage(encoder: encoder, voiceActivity: voiceActivity, vadRollSubgroup: true)
        let sinkA = try makeSink()
        let sinkB = try makeSink()
        let pubA = try makePublication(stage: stage, sink: sinkA)
        let pubB = try makePublication(stage: stage, sink: sinkB)

        voiceActivity.postActivity(.speechStart)
        stage.onFrame(try makeCameraFrame(), timestamp: .now)
        #expect(encoder.writes.last == true)
        encoder.emit(try makeFrame(idr: true))

        voiceActivity.postActivity(.speechEnd)
        stage.onFrame(try makeCameraFrame(), timestamp: .now)
        #expect(encoder.writes.last == false)
        encoder.emit(try makeFrame(idr: false))

        #expect(sinkA.published.last?.subgroupId == 1)
        #expect(sinkB.published.last?.subgroupId == 1)
        withExtendedLifetime((pubA, pubB)) {}
    }

    @Test("Released publication stops being fed")
    func releasedPublicationStopsBeingFed() throws {
        guard AVCaptureDevice.systemPreferredCamera != nil else { return }
        let encoder = MockEncoder()
        let stage = try makeStage(encoder: encoder)
        let sinkA = try makeSink()
        var pubA: H264Publication? = try makePublication(stage: stage, sink: sinkA)
        weak var weakB: H264Publication?
        try {
            let pubB = try makePublication(stage: stage, sink: try makeSink())
            weakB = pubB
        }()
        #expect(weakB == nil)

        encoder.emit(try makeFrame(idr: true))
        #expect(sinkA.published.count == 1)

        pubA = nil
        stage.onFrame(try makeCameraFrame(), timestamp: .now)
        #expect(encoder.writes.isEmpty)
        withExtendedLifetime(pubA) {}
    }
}
