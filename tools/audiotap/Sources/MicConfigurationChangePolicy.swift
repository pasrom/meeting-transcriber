import CoreAudio
import Foundation

/// What a microphone input is opened on and delivers: the device and the hardware-side format the tap was installed for.
struct MicEngineConfiguration: Equatable, Sendable {
    var deviceID: AudioDeviceID
    var sampleRate: Double
    var channelCount: UInt32
    var formatID: AudioFormatID = kAudioFormatLinearPCM
    var formatFlags: AudioFormatFlags = kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved
    var bitsPerChannel: UInt32 = 32
}

/// What a configuration change finds on a pinned engine.
struct MicConfigurationChangeReading: Equatable, Sendable {
    /// Right after the configured device was pinned and the unit confirmed it.
    var atStart: MicEngineConfiguration
    var now: MicEngineConfiguration
    var isRunning: Bool
    /// The configured UID still resolves to the device pinned at start. The
    /// unit can keep reporting a device that was just unplugged.
    var pinnedDevicePresent = true
}

enum MicConfigurationChangeAction: Equatable, Sendable {
    case restart
    case ignore
}

/// Whether a change reported by the microphone input has to restart it
/// (issues #706, #724).
///
/// `MicInputSession` only reports a change that moved its device away from what
/// it was opened as, so for it this is a second look, which keeps a pinned input
/// that went back meanwhile. What follows was measured on `AVAudioEngine`.
///
/// Pinning a configured device on a fresh `AVAudioEngine` moves its input unit
/// off the private default-device aggregate the engine binds it to, and the
/// engine reports that move as a configuration change about 100 ms after it
/// started. Measured on macOS 26 with the built-in microphone, configured
/// while also being the system default: one change per engine, after which the
/// unit is still on the pinned device, in the same format, running and
/// delivering. Restarting on that change built a new engine that pinned again
/// and was told again, about five times a second with no buffer in between,
/// for the whole call. Which device is configured does not matter, only that
/// one is; with nothing pinned no such change was raised.
///
/// Only a pinned engine is judged here: an unpinned unit sits on the
/// aggregate, whose ID stays put when the default input changes beneath it,
/// so an unchanged reading would prove nothing. No reading (nil) restarts.
/// The progress watchdog is the net for a change ignored wrongly, or never
/// raised at all: an engine that stops delivering buffers is rebuilt at its
/// next deadline, and one that keeps delivering is judged at each check by
/// what its buffers show (`MicDeliveryPolicy`, issue #1107): a rate it was not
/// started for rebuilds it, and a run of exact zeros, or signal back after
/// one, takes this same reading.
///
/// A change of the system default input is judged the same way while
/// capturing: a pinned engine is not on the default, so the same reading
/// decides whether it still stands as it started (see
/// `handleDefaultInputDeviceChanged`).
enum MicConfigurationChangePolicy {
    static func decide(_ reading: MicConfigurationChangeReading?) -> MicConfigurationChangeAction {
        guard let reading, reading.isRunning, reading.pinnedDevicePresent,
              reading.now == reading.atStart else { return .restart }
        return .ignore
    }
}
