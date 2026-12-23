import CoreAudio
import Foundation
import os

private let logger = Logger(subsystem: "com.meetingtranscriber.audiotap", category: "MicCapture")

/// Registers and removes the microphone handler's listener for the system's
/// default-input-device changes. A seam so a test can watch the handler add
/// and remove its listener without registering one on the host, where a real
/// device change would reach it and restart the capture under the test's feet.
struct DefaultInputListenerRegistrar: Sendable {
    /// Registers the listener, delivered on the main queue. Returns what
    /// removes it again, nil if it could not be registered.
    let add: @Sendable (@escaping @Sendable () -> Void) -> (@Sendable () -> Void)?
    /// Reads the UID of the system default input, for the capture event log:
    /// when the listener fires, and once at the start of a recording for the
    /// "before" of the first change. Here beside the listener so a test can
    /// count the reads.
    var readDefaultInputUID: @Sendable () -> String? = { defaultDeviceUID(kAudioHardwarePropertyDefaultInputDevice) }

    /// The real CoreAudio registration on the system object.
    static let system = Self { register($0) }

    /// `AudioObjectAddPropertyListener` or its counterpart, on the system object.
    typealias HALCall = @Sendable (
        UnsafePointer<AudioObjectPropertyAddress>, AudioObjectPropertyListenerProc, UnsafeMutableRawPointer?,
    ) -> OSStatus

    /// Through `MicInputListeners`: a block listener removed from Swift was
    /// measured to stay registered, so every recording would leave one behind
    /// for the life of the app.
    static func register(
        _ listener: @escaping @Sendable () -> Void,
        adding: HALCall = { AudioObjectAddPropertyListener(AudioObjectID(kAudioObjectSystemObject), $0, $1, $2) },
        removing: @escaping HALCall = { AudioObjectRemovePropertyListener(AudioObjectID(kAudioObjectSystemObject), $0, $1, $2) },
    ) -> (@Sendable () -> Void)? {
        let id = MicInputListeners.shared.add { _ in DispatchQueue.main.async(execute: listener) }
        var address = defaultInputAddress
        let status = adding(&address, MicInputListeners.listenerProc, UnsafeMutableRawPointer(bitPattern: id))
        guard status == noErr else {
            MicInputListeners.shared.remove(id)
            logger.warning("Failed to install device change listener (status: \(status, privacy: .public))")
            return nil
        }
        return {
            MicInputListeners.shared.remove(id)
            var address = defaultInputAddress
            let status = removing(&address, MicInputListeners.listenerProc, UnsafeMutableRawPointer(bitPattern: id))
            if status != noErr {
                logger.warning("Failed to remove device change listener (status: \(status, privacy: .public))")
            }
        }
    }

    private static let defaultInputAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultInputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain,
    )
}
