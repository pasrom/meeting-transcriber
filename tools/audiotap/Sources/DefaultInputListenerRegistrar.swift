import CoreAudio
import Foundation
import os

private let logger = Logger(subsystem: "com.meetingtranscriber.audiotap", category: "MicCapture")

/// Registers and removes the microphone handler's listeners for the system's
/// default input and its list of devices; the app track registers its listeners
/// for the default output and the list of processes through `register` too. A
/// seam so a test can watch the handler add and remove them without registering
/// any on the host, where a real device change would reach it and restart the
/// capture under the test's feet.
struct DefaultInputListenerRegistrar: Sendable {
    /// Registers the listener, delivered on the main queue. Returns what
    /// removes it again, nil if it could not be registered.
    let add: @Sendable (@escaping @Sendable () -> Void) -> (@Sendable () -> Void)?
    /// Reads the UID of the system default input, for the capture event log:
    /// when the listener fires, and once at the start of a recording for the
    /// "before" of the first change. Here beside the listener so a test can
    /// count the reads.
    var readDefaultInputUID: @Sendable () -> String? = { defaultDeviceUID(kAudioHardwarePropertyDefaultInputDevice) }

    /// The same as `add` for changes of the list of audio devices.
    var addDeviceList: @Sendable (@escaping @Sendable () -> Void) -> (@Sendable () -> Void)? = { _ in nil }

    /// The real CoreAudio registration on the system object.
    static let system = Self(
        add: { register($0, for: kAudioHardwarePropertyDefaultInputDevice) },
        addDeviceList: { register($0, for: kAudioHardwarePropertyDevices) },
    )

    /// `AudioObjectAddPropertyListener` or its counterpart, on the system object.
    typealias HALCall = @Sendable (
        UnsafePointer<AudioObjectPropertyAddress>, AudioObjectPropertyListenerProc, UnsafeMutableRawPointer?,
    ) -> OSStatus

    /// Through `MicInputListeners`: a block listener removed from Swift was
    /// measured to stay registered, so every recording would leave one behind
    /// for the life of the app.
    static func register(
        _ listener: @escaping @Sendable () -> Void,
        for selector: AudioObjectPropertySelector,
        adding: HALCall = { AudioObjectAddPropertyListener(AudioObjectID(kAudioObjectSystemObject), $0, $1, $2) },
        removing: @escaping HALCall = { AudioObjectRemovePropertyListener(AudioObjectID(kAudioObjectSystemObject), $0, $1, $2) },
    ) -> (@Sendable () -> Void)? {
        let id = MicInputListeners.shared.add { _ in DispatchQueue.main.async(execute: listener) }
        var address = Self.address(selector)
        let status = adding(&address, MicInputListeners.listenerProc, UnsafeMutableRawPointer(bitPattern: id))
        guard status == noErr else {
            MicInputListeners.shared.remove(id)
            logger.warning("Failed to install device change listener (status: \(status, privacy: .public))")
            return nil
        }
        return {
            MicInputListeners.shared.remove(id)
            var address = Self.address(selector)
            let status = removing(&address, MicInputListeners.listenerProc, UnsafeMutableRawPointer(bitPattern: id))
            if status != noErr {
                logger.warning("Failed to remove device change listener (status: \(status, privacy: .public))")
            }
        }
    }

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain,
        )
    }
}
