import CoreAudio
import Foundation

/// The input device the microphone diagnostics name.
///
/// It exists because the diagnostics answered a different question than the one
/// they were asked. They resolved `kAudioHardwarePropertyDefaultInputDevice`,
/// the system default, while the engine may have been pointed at another
/// device. With a device configured the line then named a microphone that was
/// not recording, so a field report built on it could not be resolved either
/// way (issue #724).
///
/// `uid` and `name` are optional separately: CoreAudio can answer one property and
/// decline the other, and a name without a UID is still worth printing.
///
/// `transportType` is what `MicRawArrayDetector` keys on to tell the built-in mic
/// apart from any other input, and what the debug line prints; the input
/// volume is read only by the channel-0 diagnostics. No field has a default,
/// so the memberwise initializer makes a reader that forgets one fail to
/// compile.
struct MicInputDevice: Equatable, Sendable {
    let uid: String?
    let name: String?
    /// `kAudioDevicePropertyTransportType`, nil when CoreAudio declined it.
    let transportType: UInt32?
    /// The input volume scalar when the device was read, nil when it has none.
    let inputVolume: Float?
}

/// The `[debug] Mic input device:` line after the name, which its owner may have chosen and
/// which the logging site therefore adds as a private value.
///
/// Composed here rather than interpolated at the logging site so the effect is
/// assertable: a test can prove that the device the session reported is the
/// device the line names, which counting the read alone never showed.
///
/// The device is named by its token from `tokens`, the recording's event log,
/// and never by its UID, which holds a Bluetooth device's MAC address.
///
/// The shape is what a log reader greps for and what field reports quote, so
/// two things are held fixed: a field CoreAudio would not answer stays `"?"`,
/// and the rate keeps the `%f` rendering os_log gave it (`24000.000000`, not
/// `24000.0`).
func micInputDeviceLogLine(
    device: MicInputDevice?, tokens: CaptureEventLog, hardwareRate: Double, hardwareChannels: UInt32,
) -> String {
    let rate = String(format: "%f", hardwareRate)
    return "device=\(tokens.logToken(forUID: device?.uid)) transport=\(transportTypeName(device?.transportType))"
        + " hwRate=\(rate) hwChannels=\(hardwareChannels)"
}
