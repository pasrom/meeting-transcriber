@testable import Audio
import AudioTapLib
@testable import MeetingTranscriber
import XCTest

// The `RecordingProvider` doubles, split out of `TestHelpers.swift` when that
// file reached the 600-line cap. `ThrowingRecorder` lives here rather than in a
// file of its own because the two stand in for the recorder at the same seam: a
// test picks between them by which outcome it needs, a stop that completes or a
// start that cannot open.

/// A `MockRecorder` that can complete a stop. Without `mixPath` its `stop()`
/// throws `noAudioData`, which is the *lost recording* path, not the happy one —
/// a test that means to exercise a clean stop and forgets this pins the wrong
/// behaviour as correct.
@MainActor
func makeMockRecorder() -> MockRecorder {
    let recorder = MockRecorder()
    recorder.mixPath = URL(fileURLWithPath: "/tmp/test_mix.wav")
    return recorder
}

/// Mock recorder that returns a pre-prepared fixture WAV as the recording result.
@MainActor
class MockRecorder: RecordingProvider {
    var mixPath: URL?
    var appPath: URL?
    var micPath: URL?
    var startCalled = false
    var stopCalled = false

    /// Args captured from the last `start(...)` so tests can pin that `WatchLoop`
    /// threads them through (appPID, noMic, micDeviceUID) instead of only checking
    /// `startCalled`. Defaults are deliberately "impossible" values so an unset or
    /// dropped argument fails an equality assertion rather than passing silently.
    var capturedSource: RecordingSource?
    var capturedMicDeviceUID: String?
    var capturedDebugLogging = false

    /// Per-channel level overrides for asymmetric-silence tests. Both default to -120
    /// (silence) so existing tests that don't touch these see the same behavior as
    /// the protocol's default implementations.
    var micLevelDBFS: Double = -120
    var appLevelDBFS: Double = -120
    /// Whether a channel's capture restart was abandoned (issue #588). Default
    /// false, matching the protocol's default, so existing tests are unaffected.
    var micCaptureGaveUp = false
    var appCaptureGaveUp = false
    var appCaptureStartFailure: AppStartFailure?
    /// Whether the microphone's first start timed out (issue #778). Default
    /// false, matching the protocol's default.
    var micCaptureStartTimedOut = false
    /// Whether the silent-track watchdog stopped rebuilding (issue #672).
    /// Default false, matching the protocol's default.
    var appSilentTrackWatchdogGaveUp = false
    /// Whether the microphone's delivery watch stopped rebuilding (issue
    /// #1107). Default false, matching the protocol's default.
    var micDeliveryUnrecovered = false
    /// Why the app track lost audio on the way to its file. Default nil,
    /// matching the protocol's default.
    var appWriteFailure: TrackWriteFailure?
    var micWriteFailure: TrackWriteFailure?
    /// Whether the app tap carries only a sub-step noise floor (issue #699).
    /// Default false, matching the protocol's default.
    var appCarriesOnlyNoiseFloor = false
    var otherAppInCall: String?
    /// Whether the recording captured 3 s of audio from the built-in mic's raw
    /// array (issue #1090). Default false, matching the protocol's default.
    var micEnteredRawArrayState = false
    /// Whether the microphone session in use is on that array right now.
    var micOnRawArray = false
    var micRawArrayBoosted = false
    /// Whether the microphone stalled for lack of audio (issues #724, #706).
    var micCaptureStall = MicCaptureStall()
    /// The recording's capture event log (issue #1108). Empty by default,
    /// matching the protocol's default.
    var captureEvents: CaptureEventLogSnapshot {
        get {
            captureEventsReads += 1
            return storedCaptureEvents
        }
        set {
            storedCaptureEvents = newValue
            captureEventsVersion += 1
        }
    }

    private var storedCaptureEvents = CaptureEventLogSnapshot.empty
    /// Moves with every assignment, as a log's version moves with every event.
    private(set) var captureEventsVersion = 0
    /// How often the events were read, which is a copy of the log in the real
    /// recorder.
    private(set) var captureEventsReads = 0

    /// What the capture layer reports about each channel. Defaults describe a
    /// channel delivering signal right now, so a test has to say explicitly
    /// that a channel is broken before the controller can report it. Deriving
    /// these from the levels above would put the very conflation this exists to
    /// remove back into the tests: -120 dBFS is a muted device, a dead tap and
    /// a channel that was never opened all at once.
    var micSignalAges: ChannelSignalAges = .deliveringSignalNow
    var appSignalAges: ChannelSignalAges = .deliveringSignalNow

    /// Off by default, like the protocol: a test opts in to a mutable microphone.
    var canMuteMic = false
    var isMicMuted = false

    private(set) var setMicMutedCallCount = 0

    func setMicMuted(_ muted: Bool) {
        setMicMutedCallCount += 1
        isMicMuted = muted
    }

    /// Whether `start` was asked to begin muted. Read at the start, so a
    /// request that comes after it does not count.
    private var muteFromStart = false
    private(set) var startedMicMuted = false

    func muteMicFromStart() {
        muteFromStart = true
    }

    /// Overrides the `recordingStartDate` `stop()` reports. `nil` (default)
    /// yields `Date()` at stop time, matching a real recorder; set it to pin a
    /// specific meeting-start time (e.g. filename-anchoring tests).
    var recordingStartDate: Date?

    /// Overrides the `recordingStopDate` `stop()` reports. `nil` (default)
    /// yields `Date()` at stop time, matching a real recorder.
    var recordingStopDate: Date?

    /// What `stop()` reports as the start of the tracks' timeline.
    var timelineStartDate: Date?

    /// What `stop()` reports as the mic offset and the mute times.
    var micDelay: TimeInterval = 0
    var micMuteIntervals: [MicMuteInterval] = []

    /// What the loop said the recording is about, and how much of it before
    /// the start.
    private(set) var contexts: [RecordingContext] = []
    private(set) var contextsBeforeStart = 0

    func noteContext(_ context: RecordingContext) {
        contexts.append(context)
        if !startCalled { contextsBeforeStart += 1 }
    }

    /// Run by `start` before anything else, for a test that needs something to
    /// happen during the start, or the start to fail.
    var onStart: (() throws -> Void)?

    func start(source: RecordingSource, micDeviceUID: String?, debugLogging: Bool) throws {
        try onStart?()
        capturedDebugLogging = debugLogging
        startCalled = true
        capturedSource = source
        capturedMicDeviceUID = micDeviceUID
        startedMicMuted = muteFromStart
        if muteFromStart { isMicMuted = true }
    }

    /// Awaited before the stop returns, for a test that needs the loop to be
    /// busy mixing while something else happens.
    var stopGate: (() async -> Void)?

    func stopOffMain() async throws -> RecordingResult {
        await stopGate?()
        return try stop()
    }

    func stop() throws -> RecordingResult {
        stopCalled = true
        // Like `DualSourceRecorder`, whose every stop clears the mute: a caller
        // that reads the mute after the stop reads false here too.
        isMicMuted = false
        guard let mix = mixPath else {
            throw RecorderError.noAudioData
        }
        return RecordingResult(
            mixPath: mix,
            appPath: appPath,
            micPath: micPath,
            micDelay: micDelay,
            recordingStartDate: recordingStartDate ?? Date(),
            recordingStopDate: recordingStopDate ?? Date(),
            timelineStartDate: timelineStartDate,
            micMuteIntervals: micMuteIntervals,
        )
    }
}

/// A recorder whose `start` fails the way a busy or absent input device does.
/// Injected through the `makeRecorder:` seam so the non-permission failure arm
/// is reachable without hardware. Shared so the files that need it don't reach
/// across into each other.
@MainActor
final class ThrowingRecorder: RecordingProvider {
    func start(source _: RecordingSource, micDeviceUID _: String?, debugLogging _: Bool) throws {
        throw RecorderError.noAudioData
    }

    func stop() throws -> RecordingResult {
        throw RecorderError.notRecording
    }
}
