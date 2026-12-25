import Foundation

/// Everything one capture session is configured with, in one value.
///
/// It exists so that the capture options are described in exactly one list.
/// The session used to take them as ten init parameters, and the app carried a
/// parallel struct of its own plus a hand-written mapping onto that init — so a
/// new option had to be added in three places, and an option missing from the
/// middle one fell back to its default for every real recording without
/// anything failing to say so. There is no mapping left to forget.
///
/// The defaults below are a deliberate affordance, not the old hazard: a caller
/// leaving one out is choosing it, where before a caller could lose an option
/// it had already set.
///
/// Deliberately *not* `@available`-gated, unlike `AudioCaptureSession`, which
/// can only exist on macOS 14.2. Nothing in here touches the hardware, and
/// gating it would force every consumer that merely *describes* a capture to
/// carry the version check too.
public struct AudioCaptureConfiguration: Sendable {
    /// PIDs to capture audio from. For Electron/WebView2 apps (Teams 2.x,
    /// Slack, Discord) this should include the root PID plus helper/renderer
    /// children; for native Cocoa apps a single-element array is fine. Ignored
    /// when `appOutputURL` is nil.
    public let pids: [pid_t]

    /// The helpers `ChromiumHelperFilter` left out of `pids`. Not tapped: the
    /// probes taken while the app track carries nothing read whether any of
    /// them renders, which is how a report names the helper the tap missed
    /// (issue #1096). Empty for every app the filter left alone.
    public let droppedHelpers: [DroppedHelper]

    /// Bundle IDs of processes outside the app that carry its call audio, as
    /// a system daemon does for Phone and FaceTime (issue #1148). Tapped along
    /// with `pids` and looked up among the Core Audio process objects at every
    /// tap the capture builds. Empty for every other app.
    public let callAudioBundleIDs: [String]

    /// Where to write the app-audio track, or nil to open no process tap at
    /// all. Nil is the microphone-only shape: the session then has exactly one
    /// channel, so a mic failure is terminal rather than the degradation it is
    /// when an app track is also being recorded.
    public let appOutputURL: URL?

    /// Where to write the mic track, or nil not to record the microphone.
    public let micOutputURL: URL?

    /// The fallback when the CATap aggregate device's rate cannot be read.
    /// Nothing asks the aggregate for a rate: it takes its main sub-device's,
    /// and `AppAudioCapture` reads that back at creation. The device may also
    /// renegotiate mid-session; every buffer is resampled to the speech rate in
    /// the IOProc regardless.
    public let sampleRate: Int
    public let channels: Int

    public let micDeviceUID: String?
    public let debugLogging: Bool

    /// Rebuild the app tap when its track sits at exact zeros while a tapped
    /// process still reports output (issue #672). Opt-in and off by default:
    /// whether a rebuild restores a dying tap is unmeasured, and each rebuild
    /// is exposed to the restart wedge of issue #588. See
    /// `SilentTrackWatchdogPolicy`.
    public let silentTrackWatchdog: Bool

    /// Optional real-time buffer callback for the app audio track (CATap
    /// output, interleaved Float32 at the tap's native rate, typically 48 kHz).
    /// Called from the IOProc thread — non-blocking.
    public let appLiveSink: LiveAudioSink?

    /// Optional real-time buffer callback for the mic track (mono Float32 at
    /// file rate, typically 16 kHz post-resample). Called from the microphone
    /// tap thread — non-blocking.
    public let micLiveSink: LiveAudioSink?

    /// Silence the microphone track from its first buffer, until the user unmutes.
    public let micStartsMuted: Bool

    /// Lift the built-in mic's raw array state to a usable level before the
    /// track is written (`MicRawArrayGain`, issue #1090). On by default: written
    /// as it arrives, that state's track can be too quiet to transcribe at all.
    public let boostQuietBuiltInMic: Bool

    /// Where the raw-array boost starts, in dB, by input device UID: the
    /// gains earlier recordings earned (`AudioCaptureResult.micRawArraySettledGain`),
    /// which the app keeps. A device without an entry starts at the default
    /// (`MicRawArrayGain.initialGainDB`). Values are clamped into
    /// `micRawArrayGainRangeDB`; a non-finite one is ignored.
    public let micRawArrayStartGains: [String: Float]

    /// The range the raw-array boost's gain stays in, for a caller that
    /// keeps gains between recordings.
    public static let micRawArrayGainRangeDB: ClosedRange<Float> = MicRawArrayGain.minGainDB ... MicRawArrayGain.maxGainDB

    /// Channels opened for the live sinks alone, with no file written: their
    /// output URL is dropped, and one without a live sink stays closed.
    ///
    /// Mixing a live-only channel with a recorded output URL in the same
    /// session is unsupported and rejected by `AudioCaptureSession.start()`.
    public let liveOnlyChannels: LiveOnlyChannels

    /// Set after the configuration is built, never at construction, because it
    /// is not the caller's decision: the e2e build's composition root injects it
    /// into a configuration the recording path assembled, and every shipped
    /// binary leaves it nil. Inert in production; an e2e build uses it to verify
    /// the mic installTap NSException recovery (issue #379).
    ///
    /// The one `var`, and the one field the init does not take. Every other
    /// field is a `let` the init must assign, so the compiler still checks that
    /// a newly added option is carried — which is the guarantee this type
    /// exists for. Add a new option as a `let`; a `var` here would be a silent
    /// nil.
    public var micDebugFault: DebugTapFault?

    /// The tracks and the capture format have no defaults on purpose. "Which
    /// tracks does this record" and "in what format" are the questions a caller
    /// has to answer out loud, and the recording path answers both from its own
    /// named constants — a default here would be a second copy of those numbers
    /// that nothing would notice drifting. What is left describes optional
    /// extras, where leaving one out is a choice.
    public init(
        pids: [pid_t],
        appOutputURL: URL?,
        micOutputURL: URL?,
        sampleRate: Int,
        channels: Int,
        droppedHelpers: [DroppedHelper] = [],
        callAudioBundleIDs: [String] = [],
        micDeviceUID: String? = nil,
        debugLogging: Bool = false,
        silentTrackWatchdog: Bool = false,
        appLiveSink: LiveAudioSink? = nil,
        micLiveSink: LiveAudioSink? = nil,
        micStartsMuted: Bool = false,
        boostQuietBuiltInMic: Bool = true,
        micRawArrayStartGains: [String: Float] = [:],
        liveOnlyChannels: LiveOnlyChannels = [],
    ) {
        self.pids = pids
        self.droppedHelpers = droppedHelpers
        self.callAudioBundleIDs = callAudioBundleIDs
        self.appOutputURL = liveOnlyChannels.contains(.app) ? nil : appOutputURL
        self.micOutputURL = liveOnlyChannels.contains(.mic) ? nil : micOutputURL
        self.sampleRate = sampleRate
        self.channels = channels
        self.micDeviceUID = micDeviceUID
        self.debugLogging = debugLogging
        self.silentTrackWatchdog = silentTrackWatchdog
        self.appLiveSink = appLiveSink
        self.micLiveSink = micLiveSink
        self.micStartsMuted = micStartsMuted
        self.boostQuietBuiltInMic = boostQuietBuiltInMic
        self.micRawArrayStartGains = micRawArrayStartGains
        self.liveOnlyChannels = liveOnlyChannels
    }

    /// Whether the session opens an app tap: for a track file or for the live sink alone.
    var capturesApp: Bool {
        appOutputURL != nil || liveOnlyChannels.contains(.app) && appLiveSink != nil
    }

    /// Whether the session opens the microphone: for a track file or for the live sink alone.
    var capturesMic: Bool {
        micOutputURL != nil || liveOnlyChannels.contains(.mic) && micLiveSink != nil
    }

    /// Whether one channel keeps an output URL while `liveOnlyChannels` requests
    /// live-only capture, which `AudioCaptureSession.start()` rejects.
    var hasMixedRecordedAndLiveOnly: Bool {
        !liveOnlyChannels.isEmpty && (appOutputURL != nil || micOutputURL != nil)
    }
}
