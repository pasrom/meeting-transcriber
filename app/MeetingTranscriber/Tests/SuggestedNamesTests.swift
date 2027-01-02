@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline
import SwiftUI
import ViewInspector
import XCTest

/// Names a program suggests, in the naming window: offered, and in a field only by
/// a click.
@MainActor
final class SuggestedNamesTests: XCTestCase {
    private let (voiceA, voiceB, voiceC) = ("SPEAKER_00", "SPEAKER_01", "SPEAKER_02")
    private let revision = UUID()

    private func rows(_ names: [String: String]) -> SpeakerNamingRowState {
        SpeakerNamingRowState(names: names, rerunRange: .exactly(2), revision: revision)
    }

    private func suggest(_ names: [String: String], people: [String] = [], revision: UUID? = nil) -> SpeakerNameSuggestions {
        SpeakerNameSuggestions(source: "teams-names", revision: revision ?? self.revision, state: .names(names, participants: people))
    }

    // MARK: - What a click fills

    func testAllFillsOnlyWhatTheUserLeftOpen() {
        let all = suggest([voiceA: "Alex", voiceB: "Jo", voiceC: "Kim"])
        func filled(_ names: [String: String], known: [String] = [], leftOut: Set<String> = []) -> [String: String] {
            let rows = rows(names)
            rows.leftOut = leftOut
            rows.useAll(all, known: known)
            return rows.names
        }
        let empty = [voiceA: "", voiceB: " ", voiceC: ""]
        XCTAssertEqual(filled(empty), [voiceA: "Alex", voiceB: "Jo", voiceC: "Kim"])
        XCTAssertEqual(filled([voiceA: "Typed", voiceB: "", voiceC: ""])[voiceA], "Typed")
        XCTAssertEqual(filled(empty, known: ["alex"])[voiceA], "", "a saved voice is not added to unseen")
        XCTAssertEqual(filled(empty, leftOut: [voiceA])[voiceA], "")
        XCTAssertEqual(filled([voiceA: ""]), [voiceA: "Alex"], "a voice without a row")
    }

    /// The same label is another voice after a re-run.
    func testNamesForOtherVoicesAreNotUsed() {
        let rows = rows([voiceA: ""])
        rows.useAll(suggest([voiceA: "Alex"], revision: UUID()), known: [])
        XCTAssertEqual(rows.names, [voiceA: ""])
    }

    func testReturnConfirmsNothingRightAfterAllWereFilled() {
        let rows = rows([voiceA: ""])
        rows.returnKeyGate.clicked()
        rows.useAll(suggest([voiceA: "Alex"]), known: [])
        XCTAssertFalse(rows.returnKeyGate.returnPressed(locked: false))
        XCTAssertFalse(rows.returnKeyGate.returnPressedInOwnWindow(hasName: true))
    }

    // MARK: - The window

    private func view(
        _ suggestions: SpeakerNameSuggestions?, mapping: [String: String] = ["SPEAKER_00": "SPEAKER_00", "SPEAKER_01": "SPEAKER_01"], known: [String] = [],
        participants: [String] = [],
        onAnswer: @escaping (PipelineQueue.SpeakerNamingResult) -> Void = { _ in },
    ) -> SpeakerNamingView {
        var data = PipelineQueue.SpeakerNamingData(
            jobID: UUID(), meetingTitle: "Standup", mapping: mapping,
            speakingTimes: [voiceA: 60, voiceB: 30], embeddings: [:], audioPath: nil, segments: [], participants: participants, isDualSource: false,
        )
        data.revision = revision
        return SpeakerNamingView.answering(data: data, suggestions: suggestions, knownSpeakerNames: known, gracePeriod: 0) { result in
            onAnswer(result)
            return nil
        }
    }

    private func confirmed(_ view: SpeakerNamingView, _ answers: () -> [PipelineQueue.SpeakerNamingResult]) throws -> [String: String] {
        try view.inspect().find(button: "Confirm").tap()
        guard case let .confirmed(mapping) = answers().last else { throw CocoaError(.featureUnsupported) }
        return mapping
    }

    func testASuggestionIsAButtonAndNotTheFieldsText() throws {
        var answers: [PipelineQueue.SpeakerNamingResult] = []
        let view = view(suggest([voiceA: "Alex"])) { answers.append($0) }
        XCTAssertNoThrow(try view.inspect().find(text: "suggested by teams-names"))
        XCTAssertEqual(try confirmed(view) { answers }, [:], "a name nobody clicked was confirmed")

        try view.inspect().find(viewWithAccessibilityIdentifier: A11yID.suggestedName(voiceA)).button().tap()

        XCTAssertEqual(try confirmed(view) { answers }, [voiceA: "Alex"])
        XCTAssertThrowsError(try view.inspect().find(viewWithAccessibilityIdentifier: A11yID.suggestedName(voiceB)))
    }

    func testTheButtonForAllSkipsAKnownSpeakerAndADeclinedName() throws {
        var answers: [PipelineQueue.SpeakerNamingResult] = []
        let view = view(
            suggest([voiceA: "Alex", voiceB: "Jo"]), known: ["Jo"],
        ) { answers.append($0) }
        XCTAssertNoThrow(try view.inspect().find(text: "known speaker"))

        try view.inspect().find(viewWithAccessibilityIdentifier: A11yID.useSuggestedNames).button().tap()
        XCTAssertEqual(try confirmed(view) { answers }, [voiceA: "Alex"])

        let declined = self.view(suggest([voiceA: "Alex"]), mapping: [voiceA: "Kim", voiceB: voiceB])
        try declined.inspect().find(viewWithAccessibilityIdentifier: A11yID.speakerNamePrefix + voiceA).textField().setInput("")
        XCTAssertTrue(try declined.inspect().find(viewWithAccessibilityIdentifier: A11yID.useSuggestedNames).button().isDisabled())
    }

    /// Deleting a name says something, whoever it came from. Taking it again is a
    /// click of its own.
    func testTheButtonForAllLeavesAFieldTheUserEmptied() throws {
        var answers: [PipelineQueue.SpeakerNamingResult] = []
        let view = view(suggest([voiceA: "Alex", voiceB: "Jo"])) { answers.append($0) }
        let suggestion = { try view.inspect().find(viewWithAccessibilityIdentifier: A11yID.suggestedName(self.voiceA)).button() }
        try suggestion().tap()
        try view.inspect().find(viewWithAccessibilityIdentifier: A11yID.speakerName(voiceA)).textField().setInput("")

        try view.inspect().find(viewWithAccessibilityIdentifier: A11yID.useSuggestedNames).button().tap()
        XCTAssertEqual(try confirmed(view) { answers }, [voiceB: "Jo"])

        try suggestion().tap()
        XCTAssertEqual(try confirmed(view) { answers }, [voiceA: "Alex", voiceB: "Jo"])
    }

    /// A button can still be on screen when its row has become another voice's.
    func testANameFromBeforeTheVoicesChangedIsNotUsed() throws {
        let view = view(suggest([voiceA: "Sam"], people: ["Alex"]), known: ["Jo"], participants: ["Kim"])
        let rows = try XCTUnwrap(Mirror(reflecting: view).descendant("_rows") as? State<SpeakerNamingRowState>).wrappedValue
        let inspected = try view.inspect()
        let buttons = try ["Sam", "Alex", "Jo", "Kim"].map { try inspected.find(button: $0) }
        let empty = [voiceA: "", voiceB: ""]
        rows.names[voiceB] = "Typed"
        rows.typed("", for: voiceB)
        let next = UUID()
        rows.reset(names: empty, rerunRange: .exactly(2), revision: next)

        for button in buttons {
            try button.tap()
            XCTAssertEqual(rows.names, empty)
        }
        rows.useAll(suggest([voiceB: "Alex"], revision: next), known: [])
        XCTAssertEqual(rows.names[voiceB], "Alex", "the field the user had emptied was the other voice's")
    }

    /// The same label is another voice after a re-run.
    func testASuggestionForOtherVoicesIsNotUsed() throws {
        var answers: [PipelineQueue.SpeakerNamingResult] = []
        let view = view(suggest([voiceA: "Alex"], people: ["Kim"], revision: UUID())) { answers.append($0) }
        try view.inspect().find(viewWithAccessibilityIdentifier: A11yID.suggestedName(voiceA)).button().tap()
        try view.inspect().find(button: "Kim").tap()
        XCTAssertEqual(try confirmed(view) { answers }, [:])
    }

    /// A confirm finds a profile by its exact name, so only that one is added to.
    func testANameSavedInOtherLettersIsMarkedAsTheOtherProfile() throws {
        let view = view(suggest([voiceA: "alex", voiceB: "Jo"]), known: ["Alex", "JO", "Jo"])
        XCTAssertNoThrow(try view.inspect().find(text: "similar to known speaker Alex"))
        XCTAssertNoThrow(try view.inspect().find(text: "known speaker"))
        XCTAssertTrue(try view.inspect().find(viewWithAccessibilityIdentifier: A11yID.useSuggestedNames).button().isDisabled(), "both are skipped")
    }

    /// Somebody saved stays in the list of saved voices, where a hundred others
    /// cannot hide them.
    func testAListedPersonStaysAmongTheKnown() throws {
        let view = view(suggest([:], people: ["Alex", "Jo"]), known: ["Jo"])
        XCTAssertNoThrow(try view.inspect().find(viewWithAccessibilityIdentifier: A11yID.knownName("Jo")))
    }

    /// They say nothing about a voice, so each is offered at every one, and only a
    /// click takes one.
    func testListedPeopleAreOfferedAtEveryVoice() throws {
        var answers: [PipelineQueue.SpeakerNamingResult] = []
        let view = view(suggest([:], people: ["Alex", "kim"]), participants: ["Kim"]) { answers.append($0) }
        XCTAssertEqual(try view.inspect().findAll(ViewType.Button.self) { try $0.labelView().text().string() == "Alex" }.count, 2)
        XCTAssertEqual(try view.inspect().findAll(ViewType.Text.self) { try $0.string() == "Listed by teams-names:" }.count, 2)
        XCTAssertThrowsError(try view.inspect().find(button: "kim"), "the app had read that name itself")
        XCTAssertThrowsError(try view.inspect().find(viewWithAccessibilityIdentifier: A11yID.useSuggestedNames))
        XCTAssertEqual(try confirmed(view) { answers }, [:])

        try view.inspect().find(button: "Alex").tap()

        XCTAssertEqual(try confirmed(view) { answers }, [voiceA: "Alex"])
    }

    func testTheButtonForAllTakesNoListedPerson() throws {
        var answers: [PipelineQueue.SpeakerNamingResult] = []
        let view = view(suggest([voiceA: "Alex"], people: ["Kim"])) { answers.append($0) }
        try view.inspect().find(viewWithAccessibilityIdentifier: A11yID.useSuggestedNames).button().tap()
        XCTAssertEqual(try confirmed(view) { answers }, [voiceA: "Alex"])
    }

    /// Everybody invited can be a lot, at every voice.
    func testALongListShowsTheFirstFewUntilAskedForMore() throws {
        let people = (1 ... 20).map { "Person \($0)" }
        let view = view(suggest([:], people: people), mapping: [voiceA: voiceA])
        func shown() throws -> Int {
            try view.inspect().findAll(ViewType.Button.self) { try $0.labelView().text().string().hasPrefix("Person") }.count
        }
        XCTAssertEqual(try shown(), 8)
        try view.inspect().find(viewWithAccessibilityIdentifier: A11yID.listedMore(voiceA)).button().tap()
        XCTAssertEqual(try shown(), 20)
        try view.inspect().find(viewWithAccessibilityIdentifier: A11yID.listedLess(voiceA)).button().tap()
        XCTAssertEqual(try shown(), 8)
    }

    func testNoMarkForSomebodyNew() throws {
        let view = view(suggest([voiceA: "Alex"]), known: ["Jo"])
        XCTAssertThrowsError(try view.inspect().find(text: "known speaker"))
    }

    func testTheLineAboveSaysWhereNamesComeFrom() throws {
        func line(_ state: SpeakerNameSuggestions.State) throws -> String {
            let view = view(SpeakerNameSuggestions(source: "teams-names", revision: revision, state: state))
            return try view.inspect().find(viewWithAccessibilityIdentifier: A11yID.suggestedNamesStatus).text().string()
        }
        XCTAssertEqual(try line(.asking), "Asking teams-names for names\u{2026}")
        XCTAssertEqual(try line(.names([:])), "teams-names suggested no names.")
        XCTAssertEqual(try line(.names([voiceA: "Alex"])), "teams-names suggested 1 name.")
        XCTAssertEqual(try line(.names([voiceA: "Alex", voiceB: "Jo"])), "teams-names suggested 2 names.")
        XCTAssertEqual(try line(.names([:], participants: ["Kim"])), "teams-names listed 1 person.")
        XCTAssertEqual(try line(.names([voiceA: "Alex"], participants: ["Kim", "Jo"])), "teams-names suggested 1 name and listed 2 people.")
        XCTAssertEqual(try line(.failed), "teams-names gave no usable answer. See the hook in Settings.")
        XCTAssertThrowsError(try view(nil).inspect().find(viewWithAccessibilityIdentifier: A11yID.suggestedNamesStatus))
        XCTAssertThrowsError(try view(suggest([:])).inspect().find(viewWithAccessibilityIdentifier: A11yID.useSuggestedNames))
    }

    /// Another program's text, so none of it is a link or a style.
    func testASuggestedNameIsNotReadAsMarkdown() {
        var text = ""
        dump(SuggestedNameRow(label: voiceA, name: "[x](https://example.com)", source: "*a*", saved: nil) {}.body, to: &text)
        XCTAssertTrue(text.contains("verbatim: \"[x](https://example.com)\""), text)
        XCTAssertTrue(text.contains("verbatim: \"suggested by *a*\""), text)
    }
}
