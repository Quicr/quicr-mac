// SPDX-FileCopyrightText: Copyright (c) 2026 Cisco Systems
// SPDX-License-Identifier: BSD-2-Clause

import Synchronization

extension VideoEncodeStage {
    final class VideoEncodeMeasurement: MetricsMeasurement {
        let storage = MeasurementStorage()
        let name = "VideoEncode"
        let tags: [String: String]
        private let pixels = Atomic<UInt64>(0)

        init(config: VideoCodecConfig) {
            self.tags = ["resolution": "\(config.width)x\(config.height)",
                         "bitrate": "\(config.bitrate)"]
        }

        func sentPixels(sent: UInt64, timestamp: Date?) {
            let val = pixels.wrappingAdd(sent, ordering: .relaxed).newValue
            record(field: "sentPixels", value: val as AnyObject, timestamp: timestamp)
        }

        func age(age: TimeInterval, presentationTimestamp: TimeInterval, metricsTimestamp: Date) {
            let tags = ["timestamp": "\(presentationTimestamp)"]
            record(field: "age", value: age as AnyObject, timestamp: metricsTimestamp, tags: tags)
        }

        func audioActivity(_ value: UInt8, timestamp: Date) {
            record(field: "audioActivity", value: value as AnyObject, timestamp: timestamp)
        }
    }
}
