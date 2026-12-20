import AudioTapLib
import Core
import os.log

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "DualSourceRecorder")

/// The raw-array boost's remembered gain (issue #1090): handed to the capture
/// when a recording starts and updated from it when the recording stops,
/// both only with the boost on, so with it off nothing is read or written.
extension DualSourceRecorder {
    /// The store in use for this recording, nil with the boost off.
    private var rawArrayGainStoreInUse: MicRawArrayGainStore? {
        boostQuietBuiltInMic ? micRawArrayGainStore : nil
    }

    /// For `AudioCaptureConfiguration.micRawArrayStartGains`.
    var rawArrayStartGains: [String: Float] {
        rawArrayGainStoreInUse?.startGains ?? [:]
    }

    /// After the capture stopped. A recording that earned nothing leaves the
    /// remembered gain as it was.
    func rememberRawArrayGain(_ settled: MicRawArraySettledGain?) {
        guard let settled, let stored = rawArrayGainStoreInUse?.remember(settled) else { return }
        logger.info("Mic raw array gain: stored +\(stored, format: .fixed(precision: 1), privacy: .public) dB for the next recording on this device")
    }
}
