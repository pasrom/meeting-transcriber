/// The channels a caption-only session opens for its live sinks, writing no file
/// for either. A recording leaves this empty and names its tracks by output URL;
/// `AudioCaptureSession.start()` rejects sessions that mix a live-only channel
/// with a recorded output URL.
public struct LiveOnlyChannels: OptionSet, Sendable {
    public let rawValue: Int

    public init(rawValue: Int) {
        self.rawValue = rawValue
    }

    public static let app = Self(rawValue: 1 << 0)
    public static let mic = Self(rawValue: 1 << 1)
}
