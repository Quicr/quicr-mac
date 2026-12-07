// SPDX-FileCopyrightText: Copyright (c) 2023 Cisco Systems
// SPDX-License-Identifier: BSD-2-Clause

import Foundation
@preconcurrency import AVFoundation
import Synchronization

enum H264PublicationError: LocalizedError {
    case noCamera(SourceIDType)

    public var errorDescription: String? {
        switch self {
        case .noCamera:
            return "No camera available"
        }
    }
}

final class H264Publication: PublicationInstance {
    private let logger = DecimusLogger(H264Publication.self)

    /// The MoQ sink for publishing objects.
    let sink: MoQSink

    func canPublish() -> Bool {
        self.sink.canPublish
    }

    func getStatus() -> QPublishTrackHandlerStatus {
        self.sink.status
    }

    internal let profile: Profile
    private let trackMeasurement: TrackMeasurement?
    private let measurement: VideoPublicationMeasurement?

    // Frame source.
    let stage: VideoEncodeStage

    let codec: VideoCodecConfig
    private let granularMetrics: Bool
    private let verbose: Bool
    private let keyFrameOnUpdate: Bool
    private let sframeContext: SendSFrameContext?
    private let mediaInterop: Bool
    private let appExtensionMode: AppExtensionMode
    private let orientationProvider: @Sendable () -> DecimusVideoRotation?

    // Encode callback members.
    // These all touched only serially from the callback, so don't need protecting.
    private nonisolated(unsafe) var currentSubgroupId: UInt64 = 0
    private nonisolated(unsafe) var mediaInteropSequence: UInt64 = 0
    private nonisolated(unsafe) var currentGroupId: UInt64?
    private nonisolated(unsafe) var currentObjectId: UInt64 = 0

    // True if we need to generate / are waiting for a keyframe.
    private let needsKeyFrame = Atomic(true)

    required init(profile: Profile,
                  stage: VideoEncodeStage,
                  metricsSubmitter: MetricsSubmitter?,
                  granularMetrics: Bool,
                  endpointId: String,
                  relayId: String,
                  verbose: Bool,
                  keyFrameOnUpdate: Bool,
                  sframeContext: SendSFrameContext?,
                  mediaInterop: Bool,
                  appExtensionMode: AppExtensionMode,
                  orientationProvider: @escaping @Sendable () -> DecimusVideoRotation?,
                  sink: MoQSink) throws {
        self.profile = profile
        let namespace = profile.namespace.joined()
        self.granularMetrics = granularMetrics
        self.stage = stage
        self.codec = stage.config
        if let metricsSubmitter = metricsSubmitter {
            let trackMeasurement = TrackMeasurement(type: .publish,
                                                    endpointId: endpointId,
                                                    relayId: relayId,
                                                    namespace: profile.namespace.joined())
            metricsSubmitter.register(measurement: trackMeasurement)
            self.trackMeasurement = trackMeasurement
            let measurement = H264Publication.VideoPublicationMeasurement(namespace: namespace)
            metricsSubmitter.register(measurement: measurement)
            self.measurement = measurement
        } else {
            self.trackMeasurement = nil
            self.measurement = nil
        }
        self.verbose = verbose
        self.keyFrameOnUpdate = keyFrameOnUpdate
        self.sframeContext = sframeContext
        self.mediaInterop = mediaInterop
        self.appExtensionMode = appExtensionMode
        self.orientationProvider = orientationProvider
        self.logger.info("Registered H264 publication for namespace \(namespace)")

        // Wire to MoQ.
        self.sink = sink
        self.sink.setCallbacks(
            onStatus: { [weak self] status in self?.handleStatus(status) },
            onMetrics: { [weak self] metrics in self?.trackMeasurement?.record(metrics) })

        stage.add(self)
    }

    // swiftlint:disable function_body_length cyclomatic_complexity
    /// Publish an encoded frame from ``stage``.
    func onEncoded(_ frame: EncodedVideoFrame) {
        let sample = frame.sample
        let presentationDate = frame.presentationDate
        let idr = sample.isIDR()

        guard self.canPublish() else {
            self.needsKeyFrame.store(true, ordering: .releasing)
            return
        }
        if self.needsKeyFrame.load(ordering: .acquiring) && !idr {
            self.stage.requestKeyFrame()
            return
        }

        var extensions = HeaderExtensions()

        // Prepend format data.
        let extradata: Data?
        if idr {
            // SPS + PPS.
            guard let parameterSets = try? self.handleParameterSets(sample: sample) else {
                self.logger.warning("Failed to handle parameter sets")
                return
            }

            if self.mediaInterop {
                // For media interop, extradata is AVCDecoderConfigurationRecord.
                let avccData: Data
                guard let description = sample.formatDescription,
                      let extracted = H264Utilities.extractAVCCAtom(from: description) else {
                    self.logger.warning("Failed to parse AVCDecoderConfigurationRecord")
                    return
                }
                avccData = extracted
                do {
                    try extensions.setHeader(.videoH264AVCCExtradata(avccData))
                } catch {
                    self.logger.warning("Failed to set extradata header: \(error.localizedDescription)")
                    return
                }
                extradata = nil
            } else {
                let lengthSize = MemoryLayout<UInt32>.size
                let totalSize = parameterSets.reduce(0) { current, set in
                    current + set.count + lengthSize
                }

                var workingExtradata = Data(count: totalSize)
                workingExtradata.withUnsafeMutableBytes { parameterDestination in
                    var offset = 0
                    for set in parameterSets {
                        // Copy the UInt32 length.
                        let length = UInt32(set.count).bigEndian
                        parameterDestination.storeBytes(of: length, toByteOffset: offset, as: UInt32.self)
                        offset += lengthSize

                        // Copy the parameter data.
                        let dest = parameterDestination.baseAddress!.advanced(by: offset)
                        let destBuffer = UnsafeMutableRawBufferPointer(start: dest,
                                                                       count: parameterDestination.count - offset)
                        destBuffer.copyMemory(from: set)
                        offset += set.count
                    }
                }
                extradata = workingExtradata
            }
        } else {
            extradata = nil
        }

        // Per frame extensions.
        do {
            if self.mediaInterop {
                try extensions.setHeader(.videoH264AVCCMetadata(.init(sample: sample,
                                                                      sequence: self.mediaInteropSequence,
                                                                      date: presentationDate)))
            } else {
                try extensions.setHeader(.captureTimestamp(presentationDate))
            }
        } catch {
            self.logger.warning("Failed to set media extensions: \(error.localizedDescription)")
        }

        let buffer = sample.dataBuffer!

        // Determine group and object IDs.
        let thisGroupId: UInt64
        let thisObjectId: UInt64
        if let currentGroupId = self.currentGroupId {
            if idr {
                // Start new group on key frame.
                thisGroupId = currentGroupId + 1
                thisObjectId = 0
            } else {
                // Increment object ID in current GOP.
                thisGroupId = currentGroupId
                thisObjectId = self.currentObjectId + 1
            }
        } else {
            // Start initial group ID using current time.
            assert(idr)
            thisGroupId = UInt64(Date.now.timeIntervalSince1970)
            thisObjectId = 0
        }

        // If we just rolled group, send end of (sub)group.
        if idr,
           let currentGroupId = self.currentGroupId {
            self.sink.endSubgroup(groupId: currentGroupId,
                                  subgroupId: self.currentSubgroupId,
                                  completed: true)
            self.currentSubgroupId = 0
        }

        // Do we need to roll the subgroup?
        let thisSubgroupId: UInt64
        if frame.rollSubgroup {
            self.sink.endSubgroup(groupId: thisGroupId,
                                  subgroupId: self.currentSubgroupId,
                                  completed: true)
            thisSubgroupId = self.currentSubgroupId + 1
        } else {
            thisSubgroupId = self.currentSubgroupId
        }

        // VAD header.
        let sentActivityValue = frame.activity
        if let sentActivityValue {
            do {
                try extensions.setHeader(.audioActivityIndicator(sentActivityValue.rawValue))
            } catch {
                self.logger.warning("Failed to set VAD header: \(error.localizedDescription)")
            }
        }

        // Publish.
        let orientationData = self.orientationData()
        let status = try! buffer.withContiguousStorage { ptr in // swiftlint:disable:this force_try
            let data: Data
            if extradata != nil || orientationData != nil {
                var assembled = Data(capacity: (extradata?.count ?? 0) +
                                        (orientationData?.count ?? 0) +
                                        ptr.count)
                if let extradata {
                    assembled.append(extradata)
                }
                if let orientationData {
                    assembled.append(orientationData)
                }
                assembled.append(contentsOf: ptr)
                data = assembled
            } else {
                data = .init(bytesNoCopy: .init(mutating: ptr.baseAddress!),
                             count: ptr.count,
                             deallocator: .none)
            }

            let protected: Data
            if let sframeContext = self.sframeContext {
                do {
                    protected = try sframeContext.context.mutex.withLock { context in
                        try context.protect(epochId: sframeContext.currentEpoch,
                                            senderId: sframeContext.senderId,
                                            plaintext: data)
                    }
                } catch {
                    self.logger.warning("Failed to protect data: \(error.localizedDescription)")
                    return (QPublishObjectStatus.internalError, 0)
                }
            } else {
                protected = data
            }
            guard var priority = try? self.profile.getPriority(index: idr ? 0 : 1),
                  var ttl = try? self.profile.getTTL(index: idr ? 0 : 1) else {
                self.logger.warning("Malformed profile")
                return (QPublishObjectStatus.internalError, 0)
            }
            if self.granularMetrics {
                try extensions.setHeader(.publishTimestamp(.now))
            }
            let mutableExt = self.appExtensionMode == .mutable ? extensions : nil
            let immutableExt = self.appExtensionMode == .immutable ? extensions : nil
            return (self.publish(groupId: thisGroupId,
                                 subgroupId: thisSubgroupId,
                                 objectId: thisObjectId,
                                 data: protected,
                                 priority: &priority,
                                 ttl: &ttl,
                                 extensions: mutableExt,
                                 immutableExtensions: immutableExt),
                    protected.count)
        }
        switch status.0 {
        case .ok:
            if self.verbose {
                self.logger.debug("Published: \(thisGroupId): \(thisObjectId)")
            }
            self.needsKeyFrame.store(false, ordering: .releasing)
        default:
            self.logger.warning("Failed to publish object: \(status)")
            self.needsKeyFrame.store(true, ordering: .releasing)
            self.stage.requestKeyFrame()
            return
        }

        // Update IDs on success.
        self.currentGroupId = thisGroupId
        self.currentSubgroupId = thisSubgroupId
        self.currentObjectId = thisObjectId
        if self.mediaInterop {
            self.mediaInteropSequence += 1
        }

        // Metrics.
        guard let measurement = self.measurement else { return }
        let bytes = status.1
        let sent: Date? = self.granularMetrics ? Date.now : nil
        measurement.sentFrame(bytes: UInt64(bytes),
                              timestamp: presentationDate.timeIntervalSince1970,
                              age: sent?.timeIntervalSince(presentationDate) ?? nil,
                              metricsTimestamp: sent)
        if self.granularMetrics, let sent, let sentActivityValue {
            measurement.audioActivity(sentActivityValue.rawValue, timestamp: sent)
        }
    }
    // swiftlint:enable function_body_length cyclomatic_complexity

    private func orientationData() -> Data? {
        guard let orientation = self.orientationProvider() else { return nil }
        let seiData: ApplicationSeiData
        switch self.codec.codec {
        case .h264:
            seiData = ApplicationH264SEIs()
        case .hevc:
            seiData = ApplicationHEVCSEIs()
        default:
            return nil
        }
        return OrientationSei(orientation: orientation,
                              verticalMirror: self.stage.device.position == .front)
            .getBytes(seiData, startCode: false)
    }

    internal func publish(groupId: UInt64,
                          subgroupId: UInt64,
                          objectId: UInt64,
                          data: Data,
                          priority: UnsafePointer<UInt8>?,
                          ttl: UnsafePointer<UInt16>?,
                          extensions: HeaderExtensions?,
                          immutableExtensions: HeaderExtensions?) -> QPublishObjectStatus {
        let headers = QObjectHeaders(groupId: groupId,
                                     subgroupId: subgroupId,
                                     objectId: objectId,
                                     payloadLength: UInt64(data.count),
                                     status: .available,
                                     priority: priority,
                                     ttl: ttl)
        return self.sink.publishObject(headers,
                                       data: data,
                                       extensions: extensions,
                                       immutableExtensions: immutableExtensions,
                                       streamHeaderProperties: nil)
    }

    deinit {
        self.logger.debug("Deinit")
    }

    private func handleStatus(_ status: QPublishTrackHandlerStatus) {
        self.logger.info("[\(self.profile.namespace.joined())] Status changed to: \(status)")
        if (status == .subscriptionUpdated && self.keyFrameOnUpdate) || status == .newGroupRequested {
            self.stage.requestKeyFrame()
        }
        if !self.canPublish() {
            self.needsKeyFrame.store(true, ordering: .releasing)
        } else if self.needsKeyFrame.load(ordering: .acquiring) {
            self.stage.requestKeyFrame()
        }
    }

    /// Returns the parameter sets contained within the sample's format, if any.
    /// - Parameter sample The sample to extract parameter sets from.
    /// - Returns Array of buffer pointers referencing the data. This is only safe to use during the lifetime of sample.
    private func handleParameterSets(sample: CMSampleBuffer) throws -> [UnsafeRawBufferPointer] {
        // Get number of parameter sets.
        var sets: Int = 0
        try OSStatusError.checked("Get number of SPS/PPS") {
            switch self.codec.codec {
            case .h264:
                CMVideoFormatDescriptionGetH264ParameterSetAtIndex(sample.formatDescription!,
                                                                   parameterSetIndex: 0,
                                                                   parameterSetPointerOut: nil,
                                                                   parameterSetSizeOut: nil,
                                                                   parameterSetCountOut: &sets,
                                                                   nalUnitHeaderLengthOut: nil)
            case .hevc:
                CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(sample.formatDescription!,
                                                                   parameterSetIndex: 0,
                                                                   parameterSetPointerOut: nil,
                                                                   parameterSetSizeOut: nil,
                                                                   parameterSetCountOut: &sets,
                                                                   nalUnitHeaderLengthOut: nil)
            default:
                1
            }
        }

        // Get actual parameter sets.
        var parameterSetPointers: [UnsafeRawBufferPointer] = []
        for parameterSetIndex in 0...sets-1 {
            var parameterSet: UnsafePointer<UInt8>?
            var parameterSize: Int = 0
            var naluSizeOut: Int32 = 0
            try OSStatusError.checked("Get SPS/PPS data") {
                switch self.codec.codec {
                case .h264:
                    CMVideoFormatDescriptionGetH264ParameterSetAtIndex(sample.formatDescription!,
                                                                       parameterSetIndex: parameterSetIndex,
                                                                       parameterSetPointerOut: &parameterSet,
                                                                       parameterSetSizeOut: &parameterSize,
                                                                       parameterSetCountOut: nil,
                                                                       nalUnitHeaderLengthOut: &naluSizeOut)
                case .hevc:
                    CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(sample.formatDescription!,
                                                                       parameterSetIndex: parameterSetIndex,
                                                                       parameterSetPointerOut: &parameterSet,
                                                                       parameterSetSizeOut: &parameterSize,
                                                                       parameterSetCountOut: nil,
                                                                       nalUnitHeaderLengthOut: &naluSizeOut)
                default:
                    1
                }
            }
            guard naluSizeOut == MemoryLayout<UInt32>.size else { throw "Unexpected NALU length size?" }
            parameterSetPointers.append(.init(start: parameterSet!, count: parameterSize))
        }
        return parameterSetPointers
    }
}
