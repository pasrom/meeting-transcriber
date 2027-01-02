@testable import Audio
@testable import AudioTapLib
import Foundation
@testable import MeetingTranscriber

/// A capture session that touches nothing: it throws what the test staged,
/// records what the recorder asked for, and reports back the file the test
/// wrote.
final class FakeCaptureSession: AudioCapturing {
    var startError: (any Error)?
    /// The mic track `stop()` reports, set by a test after `start()` has
    /// picked the URL and the test has written fixture audio there.
    var micTrack: URL?
    /// The raw app temp `stop()` reports; nil for the mic-only tests.
    var appTrack: URL?
    var appLevelDBFS: Double = -120
    var micLevelDBFS: Double = -120
    var appCaptureGaveUp = false
    var appCaptureStartFailure: AppStartFailure?
    var micCaptureGaveUp = false
    var micCaptureStartTimedOut = false
    var appSilentTrackWatchdogGaveUp = false
    var micDeliveryUnrecovered = false
    var appWriteFailure: TrackWriteFailure?
    var micWriteFailure: TrackWriteFailure?
    var appCarriesOnlyNoiseFloor = false
    var appUntappedCalls: [UntappedCall] = []
    var micEnteredRawArrayState = false
    var micOnRawArray = false
    var micRawArrayBoosted = false
    var micCaptureStall = MicCaptureStall()
    var captureEvents = CaptureEventLogSnapshot.empty
    var appSignalAges: ChannelSignalAges = .unknown
    var micSignalAges: ChannelSignalAges = .unknown
    /// The configuration the recorder handed the factory, so a test can
    /// assert on the choices and write to the URLs it picked.
    var lastConfiguration: AudioCaptureConfiguration?
    /// False stands in for a microphone that failed to open.
    var micOpen = true
    var measuredMicDelay: TimeInterval?
    /// The offset `stop()` reports.
    var stoppedMicDelay: TimeInterval = 0
    var muteTimeline = MicMuteTimeline()
    var micMuteIntervals: [MicMuteInterval] = []
    /// The raw-array gain `stop()` reports as earned.
    var micRawArraySettledGain: MicRawArraySettledGain?
    /// What `stop()` reports of tracks whose file the disk holds up.
    var unfinishedTracks: [UnfinishedTrack] = []
    /// The offset once those are written.
    var writtenMicDelay: TimeInterval?
    /// When the tracks begin, known once those are written.
    var writtenStartDates: (app: Date, mic: Date)?
    /// When the recorder told the session to stop. `stop()` returns only once
    /// the clock has moved past it, so a time taken after the stop is always
    /// later than this one.
    private(set) var stopCalledAt: Date?
    var hasOpenMic: Bool {
        micOpen
    }

    func setMicMuted(_ muted: Bool) -> MicMuteTimeline? {
        guard micOpen else { return nil }

        muteTimeline.setMuted(muted)
        return muteTimeline
    }

    func start() throws {
        if let startError { throw startError }
    }

    func stop() -> AudioCaptureResult {
        let calledAt = Date()
        stopCalledAt = calledAt
        while Date() <= calledAt {}
        var result = AudioCaptureResult(
            appAudioFileURL: appTrack, micAudioFileURL: micTrack,
            actualSampleRate: 16000, actualChannels: 1, micDelay: stoppedMicDelay,
        )
        result.micMuteIntervals = micMuteIntervals
        result.micRawArraySettledGain = micRawArraySettledGain
        result.unfinishedTracks = unfinishedTracks
        if let writtenMicDelay {
            var written = AudioCaptureResult(
                appAudioFileURL: appTrack, micAudioFileURL: micTrack,
                actualSampleRate: 16000, actualChannels: 1, micDelay: writtenMicDelay,
            )
            (written.appStartDate, written.micStartDate) = (writtenStartDates?.app, writtenStartDates?.mic)
            result.readAgain = { [written] in written }
        }
        return result
    }
}
