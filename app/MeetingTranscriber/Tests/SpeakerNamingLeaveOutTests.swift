@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline
@testable import SpeechProcessing
import ViewInspector
import XCTest

/// The checkbox in the naming window that leaves a voice out. What becomes of
/// the answer is `LeaveVoiceOutTests`.
@MainActor
final class SpeakerNamingLeaveOutTests: XCTestCase {
    private static let labelA = "SPEAKER_00"
    private static let labelB = "SPEAKER_01"

    private func makeData(withTranscript: Bool = true) -> PipelineQueue.SpeakerNamingData {
        var data = PipelineQueue.SpeakerNamingData(
            jobID: UUID(), meetingTitle: "Standup", mapping: [Self.labelA: "Dana", Self.labelB: Self.labelB],
            speakingTimes: [Self.labelA: 60, Self.labelB: 30], embeddings: [:], audioPath: nil, segments: [],
            participants: ["Kim"], isDualSource: false,
        )
        guard withTranscript else { return data }
        var segments = [
            TimestampedSegment(start: 0, end: 4, text: "Hello all", speaker: "Dana"),
            TimestampedSegment(start: 10, end: 14, text: "A traffic jam on the ring road heading north today", speaker: Self.labelB),
            TimestampedSegment(start: 20, end: 24, text: "And now the weather", speaker: Self.labelB),
        ]
        for (index, voice) in [Self.labelA, Self.labelB, Self.labelB].enumerated() { segments[index].voice = voice }
        data.transcript = .init(segments: segments)
        return data
    }

    private func find(
        _ identifier: String, in view: SpeakerNamingView,
    ) throws -> InspectableView<ViewType.ClassifiedView> {
        try view.inspect().find(viewWithAccessibilityIdentifier: identifier)
    }

    private func toggleMark(_ label: String, in view: SpeakerNamingView) throws {
        try find(A11yID.leaveOut(label), in: view).toggle().tap()
    }

    /// The enrollment sheet shows voices of a sample, and a meeting from an
    /// earlier version has nothing its transcript can be made from again.
    func testItIsOnlyOfferedWhereATranscriptCanBeMadeWithoutTheVoice() throws {
        let offered = SpeakerNamingView(data: makeData(), gracePeriod: 0) { _ in }
        let notOffered = SpeakerNamingView(data: makeData(withTranscript: false), gracePeriod: 0) { _ in }

        for label in [Self.labelA, Self.labelB] {
            let box = try find(A11yID.leaveOut(label), in: offered)
            XCTAssertEqual(try box.accessibilityLabel().string(), "Leave \(label) out of transcript and notes")
            XCTAssertThrowsError(try find(A11yID.leaveOut(label), in: notOffered))
        }
    }

    func testAMarkedVoiceShowsWhatGoesInPlaceOfItsName() throws {
        var announced: [String] = []
        var sut = SpeakerNamingView(data: makeData(), gracePeriod: 0) { _ in }
        sut.announce = { announced.append($0) }

        try toggleMark(Self.labelB, in: sut)

        XCTAssertThrowsError(try find(A11yID.speakerName(Self.labelB), in: sut))
        XCTAssertNoThrow(try find(A11yID.speakerName(Self.labelA), in: sut), "the other voice keeps its field")
        XCTAssertNoThrow(try find(A11yID.leaveOut(Self.labelB), in: sut), "it can be unmarked")
        let hint = try find(A11yID.leaveOutHint(Self.labelB), in: sut).text().string()
        XCTAssertEqual(
            hint,
            "2 passages go, such as “A traffic jam on the ring road heading…” and “And now the weather”. "
                + "The recording stays as it is. After Confirm this cannot be undone. Skip keeps the voice.",
        )
        XCTAssertEqual(announced, [hint])
    }

    /// A row asks with every letter typed, and a long meeting has thousands of
    /// segments.
    func testThePassagesAreCollectedOncePerTranscript() throws {
        let rows = SpeakerNamingRowState(names: [:], rerunRange: .auto)
        let transcript = try XCTUnwrap(makeData().transcript)
        let passages = rows.passages(of: Self.labelB, in: transcript)
        XCTAssertEqual(passages.count, 2, "test premise")
        // The same revision without its segments, which shows a second look.
        let emptied = try JSONDecoder().decode(
            PipelineQueue.SpeakerNamingData.TranscriptSource.self,
            from: Data(#"{"id":"\#(transcript.id.uuidString)","segments":[]}"#.utf8),
        )
        XCTAssertEqual(rows.passages(of: Self.labelB, in: emptied), passages)

        XCTAssertEqual(rows.passages(of: Self.labelB, in: .init(segments: [])), [], "a re-run is another revision")
    }

    func testTheHintCountsThePassages() {
        XCTAssertTrue(SpeakerNamingView.leaveOutHint(passages: ["Fine"]).hasPrefix("1 passage goes: “Fine”. "))
        XCTAssertTrue(SpeakerNamingView.leaveOutHint(passages: ["a", "b", "c"]).hasPrefix("3 passages go, such as “a” and “b”. "))
        XCTAssertTrue(SpeakerNamingView.leaveOutHint(passages: []).hasPrefix("Nothing in the transcript"))
    }

    func testConfirmLeavesTheMarkedVoiceOutAndNamesTheRest() throws {
        let data = makeData()
        var result: PipelineQueue.SpeakerNamingResult?
        let sut = SpeakerNamingView(data: data, gracePeriod: 0) { result = $0 }
        try toggleMark(Self.labelB, in: sut)

        try find(A11yID.confirmButton, in: sut).button().tap()

        guard case let .leavingOut(answer) = result else {
            XCTFail("\(String(describing: result))")
            return
        }
        XCTAssertEqual(answer, LeaveOutAnswer(leavingOut: [Self.labelB], names: [Self.labelA: "Dana"], of: data))
        XCTAssertEqual(answer.names, [Self.labelA: "Dana"])
    }

    func testUnmarkingBringsTheTypedNameBack() throws {
        var result: PipelineQueue.SpeakerNamingResult?
        let sut = SpeakerNamingView(data: makeData(), gracePeriod: 0) { result = $0 }
        try find(A11yID.speakerName(Self.labelB), in: sut).textField().setInput("Kim")

        try toggleMark(Self.labelB, in: sut)
        try toggleMark(Self.labelB, in: sut)

        XCTAssertEqual(try find(A11yID.speakerName(Self.labelB), in: sut).textField().input(), "Kim")
        try find(A11yID.confirmButton, in: sut).button().tap()
        guard case let .confirmed(names) = result else {
            XCTFail("\(String(describing: result))")
            return
        }
        XCTAssertEqual(names, [Self.labelA: "Dana", Self.labelB: "Kim"])
    }
}
