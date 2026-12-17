@preconcurrency import AVFoundation
import CoreAudio

/// Recognises the built-in mic in its voice-processing raw array state
/// (issue #1090).
///
/// When another app turns on voice processing for the built-in mic, the device
/// switches from 1ch to a 3ch discrete array (`0x930003`, measured in #550) and
/// `MicChannelMap` selects channel 0, a raw array element. That keeps the track
/// from being silent, but the element arrives 26 to 53 dB below the 1ch signal
/// (the offset differs by machine), with about the same SNR in float. The
/// verdict decides whether a session gets the makeup gain (`MicRawArrayGain`)
/// and whether the user is told. Voice processing in another app cannot be
/// read or switched off through a public API; this is how its effect shows.
///
/// Keyed on what makes the track a raw element, not on the one tag measured:
/// the built-in mic, by transport type, with 3 channels on the channel-0
/// path (every 3ch format takes it, see `MicChannelMap`). A virtual 16ch
/// device or a USB array takes the same selection and records at its own,
/// normal level, so the transport rules them out.
enum MicRawArrayDetector {
    /// An unidentified device, or one whose transport CoreAudio declined, does
    /// not match.
    static func matches(format: AVAudioFormat, device: MicInputDevice?) -> Bool {
        device?.transportType == kAudioDeviceTransportTypeBuiltIn && format.channelCount == 3
    }
}
