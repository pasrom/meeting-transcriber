@preconcurrency import AVFoundation
import CoreAudio

/// Recognises the built-in mic in its voice-processing raw array state
/// (issue #1090).
///
/// When another app turns on voice processing for the built-in mic, the device
/// switches from 1ch to a 3ch discrete array (`0x930003`, measured in #550) and
/// `MicChannelMap` selects channel 0, a raw array element. That keeps the track
/// from being silent, but the element is far quieter and noisier than the 1ch
/// signal: measured on one MacBook, channel 0 sat 53 dB below the 1ch track,
/// only a few dB above its own self-noise, with about 8 dB less SNR. A field
/// report saw 26 to 31 dB, so the offset is not a constant, and a makeup gain
/// would only lift the self-noise with it. Nothing here changes the signal;
/// the state is detected so the user can be told.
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
