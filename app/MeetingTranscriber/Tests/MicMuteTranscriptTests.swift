// swiftlint:disable single_test_class
@testable import Audio
import AudioTapLib
@testable import MeetingTranscriber
@testable import Pipeline
@testable import SpeechProcessing
import XCTest

final class MicMuteTranscriptTests: XCTestCase {
    private let muted = [MicMuteInterval(start: 10, end: 20)]

    func testMarkerSitsAmongTheLinesByTime() {
        let text = [
            TimestampedSegment(start: 5, end: 6, text: "before"),
            TimestampedSegment(start: 25, end: 26, text: "after"),
        ].transcriptText(note: nil, micMuted: muted)
        XCTAssertEqual(text, "[00:05] before\n[Mic muted 00:10–00:20]\n[00:25] after")
    }

    func testMarkerSortsAheadOfALineAtTheSameMoment() {
        let text = [TimestampedSegment(start: 10, end: 11, text: "remote")]
            .transcriptText(note: nil, micMuted: muted)
        XCTAssertEqual(text, "[Mic muted 00:10–00:20]\n[00:10] remote")
    }

    func testNoteStaysAboveTheMarkers() {
        let text = [TimestampedSegment]().transcriptText(note: "[note]", micMuted: muted)
        XCTAssertEqual(text, "[note]\n\n[Mic muted 00:10–00:20]")
    }

    func testTextInsideAMuteIsDropped() {
        let kept = [TimestampedSegment(start: 12, end: 15, text: "hallucinated")].removingMuted(muted)
        XCTAssertTrue(kept.isEmpty)
    }

    func testSentenceMostlyBeforeTheMuteIsKept() {
        let kept = [TimestampedSegment(start: 5, end: 11, text: "recorded")].removingMuted(muted)
        XCTAssertEqual(kept.count, 1)
    }

    func testNoIntervalsKeepEverything() {
        let kept = [TimestampedSegment(start: 12, end: 15, text: "said")].removingMuted([])
        XCTAssertEqual(kept.count, 1)
    }

    /// A 90 s microphone track muted for its first 70 s, with one sentence
    /// from the last 20 s and no word times: its estimated time spans the
    /// whole track and lies mostly inside the mute. The estimate says nothing
    /// about where the words were, so the sentence is kept.
    func testAnEstimatedSegmentIsNotJudgedByItsTime() {
        let estimated = TimestampedSegment(start: 0, end: 90, text: "spoken after the mute", timesEstimated: true)
        let measured = TimestampedSegment(start: 0, end: 90, text: "measured")

        let kept = [estimated, measured].removingMuted([MicMuteInterval(start: 0, end: 70)])

        XCTAssertEqual(kept.map(\.text), ["spoken after the mute"])
    }

    /// The words lie somewhere from 8 s to 25 s, wherever `start` and `end` put them.
    func testASegmentGoesOnlyWhereAllItsWordsCanLieInIsMuted() {
        func kept(from start: TimeInterval, to end: TimeInterval, estimated: Bool = false) -> Int {
            var segment = TimestampedSegment(start: 12, end: 13, text: "words", timesEstimated: estimated)
            segment.heardWithin = 8 ... 25
            return [segment].removingMuted([MicMuteInterval(start: start, end: end)]).count
        }

        XCTAssertEqual(kept(from: 8.2, to: 25), 1, "room before the mute")
        XCTAssertEqual(kept(from: 8, to: 24.8), 1, "room after it")
        XCTAssertEqual(kept(from: 8.001, to: 24.999), 0, "no more than rounding")
        XCTAssertEqual(kept(from: 8, to: 25, estimated: true), 0)
        XCTAssertEqual(kept(from: 40, to: 50), 1)
    }

    /// The least that can be left of Whisper's own time in a segment half muted is
    /// 0.01 s. A `Float`'s error, here ten hours in, is not something left.
    func testTheLimitIsAboveRoundingAndBelowAnythingWhisperTimes() {
        func kept(_ span: ClosedRange<TimeInterval>, from start: TimeInterval, to end: TimeInterval) -> Int {
            var segment = TimestampedSegment(start: 12, end: 13, text: "a")
            segment.heardWithin = span
            return [segment].removingMuted([MicMuteInterval(start: start, end: end)]).count
        }

        XCTAssertEqual(kept(4 ... 4.12, from: 4.1, to: 5), 1)
        XCTAssertEqual(kept(4 ... 4.02, from: 4.01, to: 5), 1)
        XCTAssertEqual(kept(36000 ... TimeInterval(Float(36000.07)), from: 35000, to: 36000.07), 0)
        XCTAssertGreaterThan(TimeInterval(Float(36000.07)), 36000.07, "or nothing is left at all")
        XCTAssertEqual(kept(12 ... 12, from: 13, to: 20), 1, "no length")
    }

    func testTheSpanMovesWithTheSegmentAndIsNotStored() throws {
        var segment = TimestampedSegment(start: 12, end: 13, text: "x")
        segment.heardWithin = 8 ... 25

        XCTAssertEqual(segment.shifted(by: 2).heardWithin, 10 ... 27)
        let stored = try JSONEncoder().encode(segment)
        XCTAssertNil(try JSONDecoder().decode(TimestampedSegment.self, from: stored).heardWithin)
        XCTAssertFalse(String(bytes: stored, encoding: .utf8)?.contains("heardWithin") ?? true)
    }

    /// Stored segments from before the flag existed decode as measured.
    func testTheEstimateFlagRoundTripsAndDefaultsToMeasured() throws {
        let encoded = try JSONEncoder().encode(TimestampedSegment(start: 0, end: 1, text: "x", timesEstimated: true))
        XCTAssertTrue(try JSONDecoder().decode(TimestampedSegment.self, from: encoded).timesEstimated)
        let old = Data(#"{"start":0,"end":1,"text":"x"}"#.utf8)
        XCTAssertFalse(try JSONDecoder().decode(TimestampedSegment.self, from: old).timesEstimated)
    }
}

final class MicMuteViabilityTests: XCTestCase {
    func testMutedThroughoutIsAppOnlyWithoutAWarning() {
        let viability = DualTrackViability.resolve(
            appFrames: 16000, micFrames: 16000, minimumFrames: 4800, micMutedFrames: 15000,
        )
        XCTAssertEqual(viability, .appOnlyMicMuted)
        XCTAssertNil(viability.droppedTrackWarning)
        XCTAssertTrue(viability.carriesAppAudio)
        XCTAssertFalse(viability.carriesMicAudio)
        XCTAssertEqual(viability.transcriptNote?.contains("muted"), true)
    }

    func testPartialMuteStaysBoth() {
        let viability = DualTrackViability.resolve(
            appFrames: 16000, micFrames: 16000, minimumFrames: 4800, micMutedFrames: 8000,
        )
        XCTAssertEqual(viability, .both)
    }

    func testEmptyMicIsStillAFault() {
        let viability = DualTrackViability.resolve(
            appFrames: 16000, micFrames: 0, minimumFrames: 4800, micMutedFrames: 0,
        )
        XCTAssertEqual(viability, .appOnly)
    }
}

final class MicMuteLogTests: XCTestCase {
    private var dir = URL(fileURLWithPath: "/")

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: dir)
    }

    func testMuteOpenAtACrashRunsToTheEndOfTheTrack() throws {
        let track = dir.appendingPathComponent("s_mic.wav")
        try AudioMixer.saveWAV(samples: [Float](repeating: 0, count: 32000), sampleRate: 16000, url: track)
        var timeline = MicMuteTimeline()
        timeline.setMuted(true)
        MicMuteLog.write(timeline, stem: "s", in: dir)

        let intervals = MicMuteLog.recoveredIntervals(stem: "s", in: dir, micTrack: track)
        XCTAssertEqual(intervals, [MicMuteInterval(start: 0, end: 2)])
        MicMuteLog.remove(stem: "s", in: dir)
        XCTAssertTrue(MicMuteLog.recoveredIntervals(stem: "s", in: dir, micTrack: track).isEmpty)
    }

    func testRecordingWithNoMuteRecoversNoIntervals() {
        let track = dir.appendingPathComponent("s_mic.wav")
        XCTAssertTrue(MicMuteLog.recoveredIntervals(stem: "s", in: dir, micTrack: track).isEmpty)
    }

    func testALogWithNoMicTrackRecoversNoIntervals() {
        var timeline = MicMuteTimeline()
        timeline.setMuted(true)
        MicMuteLog.write(timeline, stem: "s", in: dir)

        XCTAssertTrue(MicMuteLog.recoveredIntervals(stem: "s", in: dir, micTrack: nil).isEmpty)
    }
}

final class MicMuteSnapshotTests: XCTestCase {
    func testJobFromASnapshotBeforeTheFieldDecodes() throws {
        let job = PipelineJob(
            meetingTitle: "t", appName: "a", mixPath: nil, appPath: nil, micPath: nil, micDelay: 2,
            micMuteIntervals: [MicMuteInterval(start: 1, end: 3)],
        )
        XCTAssertEqual(job.micMuteSpansOnTranscript, [MicMuteInterval(start: 3, end: 5)])

        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(job)) as? [String: Any],
        )
        object.removeValue(forKey: "micMuteIntervals")
        let old = try JSONDecoder().decode(
            PipelineJob.self, from: JSONSerialization.data(withJSONObject: object),
        )
        XCTAssertTrue(old.micMuteSpansOnTranscript.isEmpty)
    }
}

/// Mute times read from disk, a reimported sidecar among them, reach `Int`
/// conversions that trap, and an overlap would count twice.
final class MicMuteIntervalSanitizingTests: XCTestCase {
    func testHugeAndNonFiniteTimesAreClippedOrDropped() {
        let intervals = [
            MicMuteInterval(start: 0, end: 1e100),
            MicMuteInterval(start: .nan, end: 5),
            MicMuteInterval(start: 3, end: .infinity),
        ].sanitized
        XCTAssertEqual(intervals, [MicMuteInterval(start: 0, end: MicMuteInterval.maxSeconds)])
        XCTAssertGreaterThan(intervals.mutedFrames(rate: 48000), 0, "converts without trapping")
        XCTAssertFalse(intervals[0].transcriptMarker.isEmpty)
    }

    func testOverlapsMergeAndEmptyOrBackwardsOnesAreDropped() {
        let intervals = [
            MicMuteInterval(start: 8, end: 12),
            MicMuteInterval(start: 2, end: 4),
            MicMuteInterval(start: 3, end: 9),
            MicMuteInterval(start: 20, end: 20),
            MicMuteInterval(start: 30, end: 25),
            MicMuteInterval(start: -5, end: 1),
        ].sanitized
        XCTAssertEqual(intervals, [MicMuteInterval(start: 0, end: 1), MicMuteInterval(start: 2, end: 12)])
    }

    func testAJobSanitizesWhatItIsGiven() {
        let job = PipelineJob(
            meetingTitle: "t", appName: "Microphone", mixPath: nil, appPath: nil, micPath: nil, micDelay: 0,
            micMuteIntervals: [MicMuteInterval(start: 0, end: 1e100)],
        )
        XCTAssertEqual(job.micMuteSpansOnTranscript, [MicMuteInterval(start: 0, end: MicMuteInterval.maxSeconds)])
    }
}
