import AudioTapLib
import Foundation

/// Abstraction for recording, enabling mock injection in tests. Class-bound:
/// `ChannelHealthController` tells recorders apart by identity.
@MainActor
package protocol RecordingProvider: AnyObject {
    func start(source: RecordingSource, micDeviceUID: String?, debugLogging: Bool) throws
    func stop() throws -> RecordingResult

    /// `stop()` with the file work (reading the tracks back, mixing, writing
    /// the mix) off the main actor. Ending the capture itself still happens on
    /// the caller's actor. What every stop of a recording uses
    /// (`WatchLoop.stopAndEnqueue`): the mix of a long recording takes
    /// seconds, which on the main actor froze the app and held a quit's
    /// budget timer. Default: the synchronous `stop()`, for doubles that have
    /// no file work to move.
    func stopOffMain() async throws -> RecordingResult

    /// Instantaneous app-audio level in dBFS. -120 when no capture session is
    /// active or the tap stopped delivering buffers in the last 0.5 s.
    /// Drives the menu-bar asymmetric-silence indicator. Default: -120
    /// (mocks that don't simulate audio levels stay silent).
    var appLevelDBFS: Double { get }

    /// Instantaneous mic level in dBFS, with the same semantics as
    /// `appLevelDBFS`.
    var micLevelDBFS: Double { get }

    /// True once a channel's capture was abandoned for good (issue #588),
    /// whether a restart attempt never returned or the retry budget ran out.
    /// The level alone cannot say this: a channel that fell silent may come
    /// back, one that gave up will not.
    /// Default false so mocks that do not simulate capture failures stay quiet.
    var appCaptureGaveUp: Bool { get }
    var micCaptureGaveUp: Bool { get }

    /// Set with `appCaptureGaveUp` when the app track never started (issue
    /// #693), which only the notice's wording depends on. Default nil.
    var appCaptureStartFailure: AppStartFailure? { get }

    /// True when the microphone's first start did not return within its
    /// deadline (issue #778) and it has not recovered since (issue #1092). Not
    /// a give-up by itself: with one, it says the give-up was that start's,
    /// not a failed restart's, which only the notice's wording depends on.
    /// Default false.
    var micCaptureStartTimedOut: Bool { get }

    /// True once the opt-in silent-track watchdog stopped rebuilding the app
    /// capture because its rebuilds did not restore signal (issue #672). Not a
    /// give-up: the channel still captures. Default false.
    var appSilentTrackWatchdogGaveUp: Bool { get }

    /// True once the microphone's delivery watch stopped rebuilding an engine
    /// that still delivers from another device or at the wrong rate (issue
    /// #1107). Not a give-up: the channel still captures. Default false.
    var micDeliveryUnrecovered: Bool { get }

    /// Why audio of the app track did not reach its file, for example a full
    /// disk; nil when all of it did. Kept for the recording. Not a give-up:
    /// the capture goes on and tries every buffer. Default nil.
    var appWriteFailure: TrackWriteFailure? { get }
    /// The same for the microphone track.
    var micWriteFailure: TrackWriteFailure? { get }

    /// The app tap's noise-floor verdict (issue #699), see
    /// `AppNoiseFloorSensor`. Default false.
    var appCarriesOnlyNoiseFloor: Bool { get }

    /// The app that runs microphone and playback at once, as a call does, while
    /// the app track has never delivered a buffer (issue #1148): its name, for
    /// the warning. Nil without one, and for a process that belongs to no app
    /// the user could record instead. Default nil.
    var otherAppInCall: String? { get }

    /// Whether this recording captured audio from the built-in mic's raw array
    /// (issue #1090), see `MicRawArrayDetector` in AudioTapLib. Latched for
    /// the recording, it drives the notice. Not a fault: the channel still
    /// delivers. Default false.
    var micEnteredRawArrayState: Bool { get }

    /// Whether the microphone session in use right now is on that array: live,
    /// false again after a restart back to 1ch. What `/state` shows. Default
    /// false.
    var micOnRawArray: Bool { get }

    /// Whether that raw-array audio was boosted to a usable level before it
    /// was written (`AppSettings.boostQuietBuiltInMic`). Latched like
    /// `micEnteredRawArrayState`; decides which notice is posted. Default false.
    var micRawArrayBoosted: Bool { get }

    /// Whether the microphone is released because it went without audio for
    /// the capture layer's whole budget, and how many times it was (issues
    /// #724, #706). Unlike a give-up it can clear: a device change brings the
    /// microphone back.
    var micCaptureStall: MicCaptureStall { get }

    /// The recording's capture event log (issue #1108), kept past the stop
    /// like `micCaptureGaveUp`, until the next start. Default: empty.
    var captureEvents: CaptureEventLogSnapshot { get }
    /// Its version, read without copying the events (`CaptureEventLog.version`).
    /// Default: the snapshot's.
    var captureEventsVersion: Int { get }

    /// How long each channel has gone without a buffer, and without one
    /// carrying signal. This is what says whether a channel is broken;
    /// `appLevelDBFS` / `micLevelDBFS` only say how loud it is, and report the
    /// same -120 for a muted device, a dead tap and a channel that was never
    /// opened. Defaults describe a channel delivering normally, so a double
    /// that does not simulate capture never looks broken.
    var appSignalAges: ChannelSignalAges { get }
    var micSignalAges: ChannelSignalAges { get }

    /// Whether this recording has an open microphone that can be muted. Default
    /// false, so a double that does not simulate mute offers no control.
    var canMuteMic: Bool { get }
    var isMicMuted: Bool { get }
    func setMicMuted(_ muted: Bool)
    /// Have the next `start` silence the microphone from its first buffer, so
    /// the mute times begin at second 0. Call before `start`; a mute set after
    /// it would let the first buffers through. Default: nothing, like
    /// `setMicMuted`.
    func muteMicFromStart()

    /// What the recording is about, kept on disk while it runs so a crash does
    /// not lose it. Call before `start`, and again when more is known. Default:
    /// nothing, for a double that keeps nothing on disk.
    func noteContext(_ context: RecordingContext)
}

extension ChannelSignalAges {
    /// A channel that delivered a buffer carrying signal just now. What a
    /// provider reports when it does not simulate capture at all, so a double
    /// has to say explicitly that a channel is broken before it can be
    /// reported as such.
    static let deliveringSignalNow = ChannelSignalAges(secondsSinceLastBuffer: 0, secondsSinceLastEnergy: 0)
}

extension RecordingProvider {
    // Async only to satisfy the requirement: a double has no file work to
    // move, so its stop stays where it is called.
    // swiftlint:disable:next async_without_await
    func stopOffMain() async throws -> RecordingResult {
        try stop()
    }

    var appLevelDBFS: Double {
        -120
    }

    var micLevelDBFS: Double {
        -120
    }

    var appCaptureGaveUp: Bool {
        false
    }

    var micCaptureGaveUp: Bool {
        false
    }

    var appCaptureStartFailure: AppStartFailure? {
        nil
    }

    var micCaptureStartTimedOut: Bool {
        false
    }

    var appSilentTrackWatchdogGaveUp: Bool {
        false
    }

    var micDeliveryUnrecovered: Bool {
        false
    }

    var appWriteFailure: TrackWriteFailure? {
        nil
    }

    var micWriteFailure: TrackWriteFailure? {
        nil
    }

    var appCarriesOnlyNoiseFloor: Bool {
        false
    }

    var otherAppInCall: String? {
        nil
    }

    var micEnteredRawArrayState: Bool {
        false
    }

    var micOnRawArray: Bool {
        false
    }

    var micRawArrayBoosted: Bool {
        false
    }

    var micCaptureStall: MicCaptureStall {
        MicCaptureStall()
    }

    var captureEvents: CaptureEventLogSnapshot {
        .empty
    }

    var captureEventsVersion: Int {
        captureEvents.version
    }

    var appSignalAges: ChannelSignalAges {
        .deliveringSignalNow
    }

    var micSignalAges: ChannelSignalAges {
        .deliveringSignalNow
    }

    var canMuteMic: Bool {
        false
    }

    var isMicMuted: Bool {
        false
    }

    func setMicMuted(_: Bool) {}

    func muteMicFromStart() {}

    func noteContext(_: RecordingContext) {}
}

/// What a recording's capture reported that `/state` serves past its stop:
/// whether the microphone gave up, and the capture event log. Kept as one
/// value by `DualSourceRecorder` for its stopped session and by
/// `ChannelHealthController` for the recording last watched, so the two are
/// set and cleared together.
package struct LastRecordingCapture: Equatable {
    package let micGaveUp: Bool
    package let events: CaptureEventLogSnapshot

    package init(micGaveUp: Bool = false, events: CaptureEventLogSnapshot = .empty) {
        self.micGaveUp = micGaveUp
        self.events = events
    }
}
