import Foundation
import os

/// Thread-safe parameter store shared between the SwiftUI MainActor and the DSP worker thread.
nonisolated final class AudioParameters: @unchecked Sendable {
    struct Values: Sendable {
        var isBypassed: Bool = false
        var wetMix: Float = 1.0
        var attenLimitDB: Float = 26.0
        var postFilterBeta: Float = 0.0
        var vocalGainDB: Float = 2.0
        var highPassHz: Float = 80.0
        var midOnly: Bool = true
        var vocalLeveler: Bool = true
    }

    struct Telemetry: Sendable {
        var inputRMS: Float = 0.0
        var outputRMS: Float = 0.0
        var estimatedSNR: Float = 0.0
        var isReceivingAudio: Bool = false
        var inferenceMs: Float = 0.0
    }

    private let valuesLock = OSAllocatedUnfairLock(initialState: Values())
    private let telemetryLock = OSAllocatedUnfairLock(initialState: Telemetry())

    func snapshot() -> Values {
        valuesLock.withLock { $0 }
    }

    func update(_ mutate: (inout Values) -> Void) {
        valuesLock.withLock { mutate(&$0) }
    }

    func setTelemetry(_ telemetry: Telemetry) {
        telemetryLock.withLock { $0 = telemetry }
    }

    func readTelemetry() -> Telemetry {
        telemetryLock.withLock { $0 }
    }
}
