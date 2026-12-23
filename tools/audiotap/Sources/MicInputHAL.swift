import CoreAudio
import Foundation

/// Something about a running input device changed.
enum MicInputDeviceEvent: Sendable {
    /// Its rate, its streams or their format, or whether it is still there.
    case configuration
    /// The HAL stopped its IO without being asked to.
    case stoppedAbnormally
}

/// Every CoreAudio call `MicInputSession` makes, so its order, its teardown
/// and its answers to errors are tested on a scripted device. `.system`, in
/// `MicInputHAL+System.swift`, is the only one that ships.
///
/// Any of these can block for as long as the HAL is stuck. The session calls
/// none of them on the main queue but the reads behind
/// `configurationChangeReading` and `isOnDefaultInput`. The recorder makes HAL
/// calls of its own there, outside this seam: it looks the configured
/// microphone up by its UID, reads the default input's UID for the event log
/// and removes its listener for the default input.
struct MicInputHAL: Sendable {
    /// `kAudioObjectUnknown` when no live device has the UID.
    var deviceForUID: @Sendable (String) -> AudioDeviceID
    /// Nil when there is no default input device.
    var defaultInputDevice: @Sendable () -> AudioDeviceID?
    /// The rate and the input streams' format as an IO proc sees them; 0
    /// channels for a device without input, nil when it did not answer.
    var configuration: @Sendable (AudioDeviceID) -> MicEngineConfiguration?
    /// The layout the device names for its input channels, nil for none.
    var inputLayoutTag: @Sendable (AudioDeviceID) -> AudioChannelLayoutTag?
    var outputStreamCount: @Sendable (AudioDeviceID) -> UInt32
    var isAlive: @Sendable (AudioDeviceID) -> Bool
    var isRunning: @Sendable (AudioDeviceID) -> Bool
    var describe: @Sendable (AudioDeviceID) -> MicInputDevice
    /// Wait a moment before asking a device again.
    var pause: @Sendable () -> Void

    /// Register `MicInputGateIOProc` with the given gate as its client data.
    var createIOProc: @Sendable (AudioDeviceID, MicInputGateReference) -> (status: OSStatus, procID: AudioDeviceIOProcID?)
    var disableOutputStreams: @Sendable (AudioDeviceID, AudioDeviceIOProcID, UInt32) -> OSStatus
    var start: @Sendable (AudioDeviceID, AudioDeviceIOProcID) -> OSStatus
    var stop: @Sendable (AudioDeviceID, AudioDeviceIOProcID) -> OSStatus
    var destroyIOProc: @Sendable (AudioDeviceID, AudioDeviceIOProcID) -> OSStatus

    /// Report events of the device until the returned closure is called. The
    /// report arrives on a thread of the HAL's and may come once more after
    /// that.
    var observe: @Sendable (AudioDeviceID, @escaping @Sendable (MicInputDeviceEvent) -> Void) -> @Sendable () -> Void
}

/// A `MicInputGate` on its way to the HAL. Sendable because every function
/// that takes one is safe from any thread, and the gate is never freed.
struct MicInputGateReference: @unchecked Sendable {
    let gate: OpaquePointer
}

/// Why an input could not be opened, past what `MicCaptureError` names.
enum MicInputError: LocalizedError, Equatable {
    /// `start` without a format and a block to deliver to.
    case notPrepared
    /// A stream of the device is not 32-bit float, which the HAL converts to
    /// unless the device was told otherwise, as by a program using it alone.
    case unsupportedSampleFormat
    case outOfMemory
    case callFailed(String, OSStatus)

    var errorDescription: String? {
        switch self {
        case .notPrepared: "The microphone was started before it was set up"
        case .unsupportedSampleFormat: "The microphone does not deliver float samples"
        case .outOfMemory: "Not enough memory to open the microphone"
        case let .callFailed(call, status): "Opening the microphone failed: \(call) returned \(status)"
        }
    }
}
