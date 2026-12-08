import Foundation

public enum MicCaptureError: LocalizedError {
    case noInputDevice
    case invalidHardwareFormat(sampleRate: Double, channelCount: UInt32)
    /// The first start did not return within `RestartArbiter.attemptTimeout`
    /// (issue #778). Its thread stays in the call for as long as it takes.
    case firstStartTimedOut

    public var errorDescription: String? {
        switch self {
        case .noInputDevice: "No microphone hardware available"

        case let .invalidHardwareFormat(sampleRate, channelCount):
            "Microphone reported an invalid format (\(sampleRate) Hz, \(channelCount) ch)"

        // The recording error when the microphone is the only track; says only what was observed.
        case .firstStartTimedOut:
            "The microphone did not respond within \(MicStartLimits.firstStartDeadlineSeconds) seconds of being "
                + "opened, so the recording could not start."
        }
    }
}
