@preconcurrency import AVFoundation
import CoreAudio

/// What a microphone read straight from its device delivers, and the
/// `AVAudioFormat` the rest of the capture sees it as.
enum MicInputFormat {
    /// What a device can have. The rest is a driver's mistake, and would trap
    /// or exhaust the memory where a buffer is sized by it.
    private static let rates = 1000.0 ... 1_000_000
    private static let channelCounts: ClosedRange<UInt32> = 1 ... 512

    /// A device's rate and the virtual formats of its input streams as one
    /// configuration, with the streams' channels added up.
    ///
    /// The sample format is that of the first stream that is not float, or the
    /// last one's if all are, so `isFloat` judges them all.
    static func configuration(
        deviceID: AudioDeviceID, sampleRate: Double, streams: [AudioStreamBasicDescription],
    ) -> MicEngineConfiguration {
        var configuration = MicEngineConfiguration(
            deviceID: deviceID, sampleRate: sampleRate, channelCount: 0, formatFlags: kAudioFormatFlagsNativeFloatPacked,
        )
        for stream in streams {
            configuration.channelCount &+= stream.mChannelsPerFrame
            guard isFloat(configuration) else { continue }
            configuration.formatID = stream.mFormatID
            configuration.formatFlags = stream.mFormatFlags
            configuration.bitsPerChannel = stream.mBitsPerChannel
        }
        return configuration
    }

    /// Whether the IO proc's buffers hold what `CMicInput` copies.
    static func isFloat(_ configuration: MicEngineConfiguration) -> Bool {
        configuration.formatID == kAudioFormatLinearPCM && configuration.bitsPerChannel == 32
            && configuration.formatFlags & kAudioFormatFlagIsFloat != 0
            && configuration.formatFlags & kAudioFormatFlagIsBigEndian == 0
    }

    /// The format the tap block gets its buffers in: float, one buffer per
    /// channel, at the device's rate and with all its channels.
    ///
    /// The layout decides how `MicChannelMap` folds them to mono, so it says
    /// what the device says. Mono and plain stereo carry none. More channels
    /// are numbered ones without a position, the layout the built-in
    /// microphone's raw array was measured to report (issue #1090), and two
    /// channels are too when the device names anything but stereo for them.
    /// Nil for a rate or channel count no device can have.
    static func tapFormat(sampleRate: Double, channelCount: UInt32, layoutTag: AudioChannelLayoutTag?) -> AVAudioFormat? {
        guard rates.contains(sampleRate), channelCounts.contains(channelCount) else { return nil }
        if channelCount == 1 || (channelCount == 2 && isPlainStereo(layoutTag)) {
            return AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: channelCount)
        }
        guard let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | channelCount)
        else { return nil }
        return AVAudioFormat(standardFormatWithSampleRate: sampleRate, channelLayout: layout)
    }

    /// Also for a device that names no layout, or spells one out channel by
    /// channel: most two-channel inputs are a left and a right.
    private static func isPlainStereo(_ tag: AudioChannelLayoutTag?) -> Bool {
        switch tag {
        case nil, kAudioChannelLayoutTag_Stereo, kAudioChannelLayoutTag_UseChannelDescriptions,
             kAudioChannelLayoutTag_UseChannelBitmap: true

        default: tag == kAudioChannelLayoutTag_Unknown | 2
        }
    }
}
