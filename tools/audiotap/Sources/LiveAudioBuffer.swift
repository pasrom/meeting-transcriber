import Foundation

/// A snapshot of audio samples delivered in real-time from a capture source.
///
/// Yielded synchronously where the capture handles its audio (the write queue
/// for app audio, the microphone's tap block for mic). Sinks should treat this as a hot path:
/// enqueue the buffer onto an actor / AsyncStream and return — no blocking
/// work, no logging, no allocation beyond what's strictly required.
public struct LiveAudioBuffer: Sendable {
    /// PCM samples. Float32 in [-1, 1]. Interleaved when `channelCount > 1`.
    public let samples: [Float]

    /// Channels in `samples` (1 = mono, 2 = stereo interleaved L/R/L/R…).
    public let channelCount: Int

    /// Sample rate in Hz that produced these samples.
    public let sampleRate: Int

    /// `mach_absolute_time()` at the moment the callback fired. Useful for
    /// aligning multiple capture sources or measuring drift over a session.
    public let hostTime: UInt64

    /// Host time from which on `samples` were captured, as far as it is known. For
    /// the microphone that of the first frame. For app audio `hostTime`, the arrival
    /// of the callback: the capture began about one IO cycle before that, so that
    /// much from before a moment can carry a time after it.
    public let capturedSince: UInt64

    /// `capturedSince` is `hostTime` if not given.
    public init(samples: [Float], channelCount: Int, sampleRate: Int, hostTime: UInt64, capturedSince: UInt64? = nil) {
        self.samples = samples
        self.channelCount = channelCount
        self.sampleRate = sampleRate
        self.hostTime = hostTime
        self.capturedSince = capturedSince ?? hostTime
    }
}

/// Closure invoked once per captured audio buffer. Called on the audio
/// callback thread — implementations must not block.
public typealias LiveAudioSink = @Sendable (LiveAudioBuffer) -> Void
