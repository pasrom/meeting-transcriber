@testable import MeetingTranscriber
@testable import SpeechProcessing
import XCTest

/// Which voice of a recording gets a stored name when several are near it, and what the others
/// get. All with the production threshold (0.40) and margin (0.10).
final class SpeakerMatcherAssignmentTests: XCTestCase {
    private let speakerA = StoredSpeaker(name: "Speaker A", embeddings: [[1, 0, 0]])
    /// 0.2 from Speaker A, so a voice can be within the threshold of both.
    private let speakerB = StoredSpeaker(name: "Speaker B", embeddings: [[0.8, 0.6, 0]])

    private func makeMatcher(_ stored: [StoredSpeaker]) throws -> SpeakerMatcher {
        let dir = try makeTempDirectory(prefix: "SpeakerMatcherAssignmentTests")
        let matcher = SpeakerMatcher(dbPath: dir.appendingPathComponent("speakers.json"))
        matcher.saveDB(stored)
        return matcher
    }

    /// `M_` sorts before `R_`, which must not decide.
    func testTheClosestVoiceGetsTheNameNotTheFirstLabel() throws {
        let matcher = try makeMatcher([speakerA])

        let result = matcher.match(embeddings: [
            "M_SPEAKER_0": [0.8, 0.6, 0], // 0.2 from Speaker A
            "R_SPEAKER_0": [1, 0, 0],
        ])

        XCTAssertEqual(result, ["M_SPEAKER_0": "M_SPEAKER_0", "R_SPEAKER_0": "Speaker A"])
    }

    /// The voice that loses Speaker A is still far closer to Speaker A than to Speaker B, so
    /// Speaker B is not what is left for it. Its candidates still show whom it sounded like.
    func testTheVoiceThatLosesANameDoesNotGetTheNextOneByElimination() throws {
        let matcher = try makeMatcher([speakerA, speakerB])

        let result = matcher.matchVerbose(embeddings: [
            "SPEAKER_0": [1, 0, 0],
            "SPEAKER_1": [0.995, 0.0999, 0], // Speaker A at 0.005, Speaker B at 0.144
        ])

        XCTAssertEqual(result["SPEAKER_0"]?.assignedName, "Speaker A")
        XCTAssertEqual(result["SPEAKER_1"]?.assignedName, "SPEAKER_1")
        XCTAssertEqual(result["SPEAKER_1"]?.topCandidates.map(\.name), ["Speaker A", "Speaker B"])
    }

    /// Nearest to Speaker B, but only by 0.05: that Speaker A is taken does not settle it.
    func testAnAmbiguousVoiceStaysUnnamedWhenItsRunnerUpIsTaken() throws {
        let matcher = try makeMatcher([speakerA, speakerB])

        let result = matcher.match(embeddings: [
            "SPEAKER_0": [1, 0, 0],
            "SPEAKER_1": [0.92, 0.392, 0], // Speaker A at 0.08, Speaker B at 0.03
        ])

        XCTAssertEqual(result, ["SPEAKER_0": "Speaker A", "SPEAKER_1": "SPEAKER_1"])
    }

    /// Somebody else who talks a lot and is just inside the threshold does not take the name
    /// from the person it belongs to, however little that person said.
    func testAForeignVoiceJustUnderTheThresholdLosesToTheRealOne() throws {
        let matcher = try makeMatcher([speakerA])

        let result = matcher.match(embeddings: [
            "SPEAKER_0": [0.61, 0.7924, 0], // 0.39 from Speaker A
            "SPEAKER_1": [0.9, 0, 0.4359], // 0.10
        ])

        XCTAssertEqual(result, ["SPEAKER_0": "SPEAKER_0", "SPEAKER_1": "Speaker A"])
    }

    /// Loudspeaker echo: the remote voice again on the microphone track, changed by the room,
    /// next to the user's own voice.
    func testTheEchoOfARemoteVoiceDoesNotTakeItsName() throws {
        let user = StoredSpeaker(name: "Speaker C", embeddings: [[0, 0, 1]])
        let matcher = try makeMatcher([speakerA, user])

        let result = matcher.match(embeddings: [
            "M_SPEAKER_0": [0.9, 0.4, 0.17], // echo of Speaker A
            "M_SPEAKER_1": [0.05, 0, 0.99],
            "R_SPEAKER_0": [0.98, 0.19, 0],
        ])

        XCTAssertEqual(result, [
            "M_SPEAKER_0": "M_SPEAKER_0", "M_SPEAKER_1": "Speaker C", "R_SPEAKER_0": "Speaker A",
        ])
    }

    /// Equally close voices: the first label, on every run. Twenty of them, so that dictionary
    /// order does not pass by luck.
    func testEquallyCloseVoicesGoByLabel() throws {
        let matcher = try makeMatcher([speakerA])
        let labels = (10 ..< 30).map { "SPEAKER_\($0)" }

        let result = matcher.match(embeddings: Dictionary(uniqueKeysWithValues: labels.map { ($0, [1, 0.1, 0]) }))

        XCTAssertEqual(result.filter { $0.key != $0.value }, ["SPEAKER_10": "Speaker A"])
    }

    /// One person in two clusters, the two-second fragment the closer one. The fragment gets the
    /// name. The long rest stays unnamed: it matched Speaker A too, so it is not Speaker D, the
    /// one participant left.
    func testTheRestOfASplitVoiceDoesNotGetTheLeftOverParticipant() throws {
        let matcher = try makeMatcher([speakerA, StoredSpeaker(name: "Speaker C", embeddings: [[0, 0, 1]])])

        let matches = matcher.matchVerbose(embeddings: [
            "SPEAKER_0": [0.95, 0.31, 0],
            "SPEAKER_1": [1, 0, 0],
            "SPEAKER_2": [0, 0, 1],
        ])
        let result = SpeakerMatcher.preMatchParticipants(
            matches: matches,
            speakingTimes: ["SPEAKER_0": 600, "SPEAKER_1": 2, "SPEAKER_2": 300],
            participants: ["Speaker A", "Speaker C", "Speaker D"],
        )

        XCTAssertEqual(result, ["SPEAKER_0": "SPEAKER_0", "SPEAKER_1": "Speaker A", "SPEAKER_2": "Speaker C"])
    }

    /// The other way round, a fragment too short to be counted loses the name and does not stop
    /// the pre-fill for the voice nobody matched.
    func testAShortFragmentThatLosesItsNameDoesNotBlockThePreFill() throws {
        let matcher = try makeMatcher([speakerA])

        let matches = matcher.matchVerbose(embeddings: [
            "SPEAKER_0": [0.95, 0.31, 0],
            "SPEAKER_1": [1, 0, 0],
            "SPEAKER_2": [0, 0, 1],
        ])
        let result = SpeakerMatcher.preMatchParticipants(
            matches: matches,
            speakingTimes: ["SPEAKER_0": 2, "SPEAKER_1": 600, "SPEAKER_2": 300],
            participants: ["Speaker A", "Speaker D"],
        )

        XCTAssertEqual(result, ["SPEAKER_0": "SPEAKER_0", "SPEAKER_1": "Speaker A", "SPEAKER_2": "Speaker D"])
    }
}
