import Foundation

/// Result returned by `AudioCaptureSession.stop()`.
public struct AudioCaptureResult: Sendable {
    /// URL of the raw app audio file (interleaved float32 PCM), nil when the
    /// session opened no process tap at all (a microphone-only recording).
    /// Distinct from a tap that ran and wrote nothing, which still yields a URL
    /// pointing at an empty file.
    public let appAudioFileURL: URL?
    /// URL of the mic audio WAV file (nil if mic was not recorded).
    public let micAudioFileURL: URL?
    /// Actual sample rate of the aggregate device (may differ from requested).
    public let actualSampleRate: Int
    /// Actual channel count of the app audio (1=mono, 2=stereo).
    public let actualChannels: Int
    /// Time delta between app and mic first frames (seconds, positive = mic started later).
    public let micDelay: TimeInterval
    /// The stretches of the mic track the user muted, in seconds of that track.
    public var micMuteIntervals: [MicMuteInterval] = []
    /// The gain the raw-array boost earned on the microphone, and on which
    /// device, for the caller to start the next recording at
    /// (`AudioCaptureConfiguration.micRawArrayStartGains`). Nil when no
    /// session earned one, the boost was off, or the mic was never on the array.
    public var micRawArraySettledGain: MicRawArraySettledGain?
    /// The tracks whose files were still being written when the stop returned,
    /// usually none. Use `whenWritten` before reading or deleting those files.
    public var unfinishedTracks: [UnfinishedTrack] = []
    /// Reads the captures once more, set with unfinished tracks only.
    var readAgain: (@Sendable () -> Self)?

    /// The result once every file is complete, however long that takes. What it
    /// says of an unfinished track can differ from this one: its very first
    /// buffer, and with it `micDelay`, may have been among what still waited.
    public func whenWritten() async -> Self {
        for track in unfinishedTracks {
            await track.finished()
        }
        return readAgain?() ?? self
    }

    /// A `public` struct's synthesized memberwise init is only `internal`, so
    /// other modules can't construct one — declare it `public` to complete the
    /// type's public API. (Lets the app's test target build fixtures directly.)
    public init(
        appAudioFileURL: URL?,
        micAudioFileURL: URL?,
        actualSampleRate: Int,
        actualChannels: Int,
        micDelay: TimeInterval,
    ) {
        self.appAudioFileURL = appAudioFileURL
        self.micAudioFileURL = micAudioFileURL
        self.actualSampleRate = actualSampleRate
        self.actualChannels = actualChannels
        self.micDelay = micDelay
    }
}

extension AudioCaptureResult {
    /// What the captures say of their tracks, after their stop. From any thread.
    @available(macOS 14.2, *)
    static func read(
        _ config: AudioCaptureConfiguration, app: AppAudioCapture?, mic: MicCaptureHandler?, micRecorded: Bool,
    ) -> AudioCaptureResult {
        // The app file is what `AppAudioCapture` WROTE: 16 kHz mono, not the device's format.
        let app = config.appOutputURL == nil ? nil : app
        var result = make(
            appOutputURL: config.appOutputURL,
            micOutputURL: config.micOutputURL,
            configured: (sampleRate: config.sampleRate, channels: config.channels),
            app: AppReadings(
                firstFrameTicks: app?.appFirstFrameTime ?? 0,
                sampleRate: app?.outputSampleRate ?? 0,
                channels: app?.outputChannels ?? 0,
            ),
            mic: MicReadings(recorded: micRecorded, firstFrameTicks: micRecorded ? (mic?.firstFrameTime ?? 0) : 0),
        )
        result.micMuteIntervals = micRecorded ? (mic?.muteIntervals ?? []) : []
        // After the mic's stop, which collects what its last session earned.
        result.micRawArraySettledGain = mic?.rawArraySettledGain
        return result
    }

    /// First-frame + output-format readings from the app-audio track at stop().
    struct AppReadings {
        let firstFrameTicks: UInt64
        let sampleRate: Int
        let channels: Int
    }

    /// Mic-track reading at stop(): whether a mic was actually recorded (mic
    /// start can fail, leaving app-audio only) plus its first-frame ticks.
    struct MicReadings {
        let recorded: Bool
        let firstFrameTicks: UInt64
    }

    /// Builds the `AudioCaptureSession.stop()` result from the two tracks' raw
    /// readings, split out of the hardware glue so the delay / rate / channel
    /// arithmetic is unit-testable. Ticks are `mach_absolute_time` values (0 when
    /// that track never delivered a frame). `micDelay` is the mic-minus-app
    /// first-frame delta in seconds — positive when the mic started later — and is
    /// only non-zero when a mic was recorded AND both tracks produced a frame.
    /// Sample rate / channels fall back to `configured` when the app track
    /// reported 0 (never wrote output).
    static func make(
        appOutputURL: URL?,
        micOutputURL: URL?,
        configured: (sampleRate: Int, channels: Int),
        app: AppReadings,
        mic: MicReadings,
    ) -> AudioCaptureResult {
        let bothRecorded = appOutputURL != nil && micOutputURL != nil && mic.recorded
        let measured = bothRecorded ? measuredMicDelay(app: app.firstFrameTicks, mic: mic.firstFrameTicks) : nil
        return AudioCaptureResult(
            appAudioFileURL: appOutputURL,
            micAudioFileURL: mic.recorded ? micOutputURL : nil,
            actualSampleRate: app.sampleRate > 0 ? app.sampleRate : configured.sampleRate,
            actualChannels: app.channels > 0 ? app.channels : configured.channels,
            micDelay: measured ?? 0,
        )
    }

    /// Microphone minus app, in seconds, from the first-frame ticks of two
    /// recorded tracks. Nil until both have one.
    static func measuredMicDelay(app: UInt64, mic: UInt64) -> TimeInterval? {
        guard app > 0, mic > 0 else { return nil }
        return machTicksToSeconds(mic) - machTicksToSeconds(app)
    }
}
