@preconcurrency import AVFoundation

/// The system default microphone, opened only to learn whether audio arrives.
///
/// The app's permission check opens it through here, so the check goes the same
/// way as a recording and shares its teardown: nothing the HAL may still call
/// is freed, and a stuck HAL holds up neither.
///
/// Whether the app may use the microphone is not answered here. macOS hands an
/// IO proc without the grant zeros and no error, exactly what a muted
/// microphone delivers, so ask for the authorization status first. That also
/// matters because opening an input nobody was asked about yet raises the
/// permission prompt.
public struct MicInputProbe: Sendable {
    /// Why the default input is not open.
    public enum Failure: Error {
        /// It is in the middle of a change, or stopped being the default
        /// while it was opened. Opening it again can work.
        case deviceChanging
        /// It delivers samples the recorder does not read either.
        case unsupportedSampleFormat
        /// There is none, or it refused.
        case notOpened(any Error)
    }

    private let session: MicInputSession

    /// Whether the device is not what it was opened as at the moment. Its
    /// audio is thrown away meanwhile, so none arriving says nothing about the
    /// microphone. Goes back to false when the device does.
    public var isHoldingAudioBack: Bool {
        session.isHoldingAudioBack
    }

    /// Give the input back. Waits at most about two seconds, for no HAL call.
    public func close() {
        session.teardown()
    }

    /// Hands every block of audio, silent or not, to `onAudio` on a thread of
    /// its own. Throws a `Failure`. Not on the main queue: a stuck HAL can hold
    /// it for good.
    public static func open(onAudio: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws -> Self {
        try open(on: MicInputSession(), onAudio: onAudio)
    }

    static func open(
        on session: MicInputSession, onAudio: @escaping @Sendable (AVAudioPCMBuffer) -> Void,
    ) throws -> Self {
        do {
            try session.installTap(format: session.hardwareFormat(deviceUID: nil)) { buffer, _ in onAudio(buffer) }
        } catch MicInputError.unsupportedSampleFormat {
            throw Failure.unsupportedSampleFormat
        } catch MicCaptureError.invalidHardwareFormat {
            // No rate or no channels: what a device answers between two states.
            throw Failure.deviceChanging
        } catch {
            throw Failure.notOpened(error)
        }
        do {
            try session.start()
        } catch {
            throw session.defaultInputIsAsRead() ? Failure.notOpened(error) : Failure.deviceChanging
        }
        // Nobody listens for the default input, so one that moved on meanwhile
        // would leave the old device open.
        guard session.defaultInputIsAsRead() else {
            session.teardown()
            throw Failure.deviceChanging
        }
        return Self(session: session)
    }
}
