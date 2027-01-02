@testable import SpeechProcessing
import XCTest

/// Whose line a transcript segment is, by the label it was given, and what is
/// left of a transcript without one of the voices.
final class SegmentVoiceTests: XCTestCase {
    private func segment(_ start: TimeInterval, _ text: String) -> TimestampedSegment {
        TimestampedSegment(start: start, end: start + 2, text: text)
    }

    private func diarization(_ turns: [(TimeInterval, String)], names: [String: String] = [:]) -> DiarizationResult {
        DiarizationResult(
            segments: turns.map { .init(start: $0.0, end: $0.0 + 2, speaker: $0.1) },
            speakingTimes: [:], autoNames: names, embeddings: nil,
        )
    }

    func testEachSegmentKeepsItsLabelNextToTheNameItShows() {
        let labeled = DiarizationProcess.assignSpeakers(
            transcript: [segment(0, "one"), segment(30, "far from every turn")],
            diarization: diarization([(0, "SPEAKER_0"), (20, "SPEAKER_1")], names: ["SPEAKER_0": "Dana", "SPEAKER_1": "Dana"]),
        )

        XCTAssertEqual(labeled.map(\.speaker), ["Dana", "Dana"])
        XCTAssertEqual(labeled.map(\.voice), ["SPEAKER_0", "SPEAKER_1"])
    }

    /// The same raw label on both tracks is two voices.
    func testTheTracksOfARecordingKeepTheirVoicesApart() {
        let same = diarization([(0, "SPEAKER_0")], names: ["SPEAKER_0": "Dana"])
        let labeled = DiarizationProcess.assignSpeakersDualTrack(
            appSegments: [segment(0, "remote")], micSegments: [segment(3, "local")],
            appDiarization: same, micDiarization: same,
        )

        XCTAssertEqual(labeled.map(\.voice), ["R_SPEAKER_0", "M_SPEAKER_0"])
        XCTAssertEqual(labeled.leavingOut(["M_SPEAKER_0"], naming: [:]).map(\.text), ["remote"])
        XCTAssertEqual(labeled.leavingOut(["R_SPEAKER_0"], naming: [:]).map(\.text), ["local"])
    }

    func testTheRestTakesItsNamesByLabel() {
        let labeled = DiarizationProcess.assignSpeakers(
            transcript: [segment(0, "one"), segment(4, "two"), segment(8, "three")],
            diarization: diarization([(0, "SPEAKER_0"), (4, "SPEAKER_1"), (8, "SPEAKER_2")]),
        )

        let rest = labeled.leavingOut(["SPEAKER_1"], naming: ["SPEAKER_0": "Dana", "SPEAKER_2": ""])

        XCTAssertEqual(rest.map(\.speaker), ["Dana", "SPEAKER_2"])
        XCTAssertEqual(rest.map(\.text), ["one", "three"])
    }

    func testThePassagesOfAVoiceAreItsOwnAlsoUnderASharedName() {
        let labeled = DiarizationProcess.assignSpeakers(
            transcript: [segment(0, "a"), segment(2, "b"), segment(4, "other"), segment(6, "c")],
            diarization: diarization(
                [(0, "SPEAKER_0"), (2, "SPEAKER_0"), (4, "SPEAKER_1"), (6, "SPEAKER_0")],
                names: ["SPEAKER_0": "Dana", "SPEAKER_1": "Dana"],
            ),
        )

        XCTAssertEqual(labeled.passagesByVoice(), ["SPEAKER_0": ["a b", "c"], "SPEAKER_1": ["other"]])
    }

    /// The segments a re-run reads are stored before anybody has a label.
    func testAnUnlabeledSegmentIsStoredAsBefore() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let json = try String(bytes: encoder.encode(segment(0, "one")), encoding: .utf8)

        XCTAssertEqual(
            json, #"{"end":2,"speaker":"","start":0,"suppressed":false,"text":"one","timesEstimated":false}"#,
        )
        let old = Data(#"{"end":2,"speaker":"Dana","start":0,"text":"one"}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(TimestampedSegment.self, from: old).voice)
    }
}
