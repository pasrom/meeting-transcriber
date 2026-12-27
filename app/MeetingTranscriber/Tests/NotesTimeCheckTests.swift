@testable import MeetingTranscriber
@testable import Pipeline
@testable import ProtocolGen
import XCTest

/// The times in the notes against the times of the transcript: what is no
/// line's time goes, without a trace in the text around it.
@MainActor
final class NotesTimeCheckTests: XCTestCase {
    private static let transcript = """
    [00:02] Alice: The movers come at 14:30.
    [12:34] Bob: Das Treffen ist um 16.15 Uhr, der Aufbau um 9 Uhr.
    [15:10] Carol: Fine, at 2:45 p.m. then.
    [1:02:05] Bob: Bye.
    """

    private func assertNotes(_ cases: [(written: String, expected: String)], file: StaticString = #filePath, line: UInt = #line) {
        let check = NotesTimeCheck(transcript: Self.transcript, meetingTime: "10:20")
        for (written, expected) in cases {
            XCTAssertEqual(check.apply(to: written).notes, expected, "from: \(written)", file: file, line: line)
        }
    }

    func testATimeOfTheTranscriptStaysAndAnyOtherGoes() {
        let result = NotesTimeCheck(transcript: Self.transcript, meetingTime: nil)
            .apply(to: "- Ship it [12:34]\n- Hire Bob [12:35]\n- Close early [1:02:05]\n")
        XCTAssertEqual(result, .init(notes: "- Ship it [12:34]\n- Hire Bob\n- Close early [1:02:05]\n", kept: 2, removed: 1))
    }

    func testTheSpellingIsTheTranscripts() {
        assertNotes([
            ("A [00:12:34]", "A [12:34]"),
            ("A [0:02]", "A [00:02]"),
            ("A [62:05], [01:02:05]", "A [1:02:05], [1:02:05]"),
            ("A [12:34](#t)", "A [12:34]"),
            ("A [1:02:06]", "A"),
        ])
    }

    func testTheTextAroundARemovedTimeIsWhole() {
        assertNotes([
            ("- A [99:59].", "- A."),
            ("- [99:59] A", "- A"),
            ("- [99:59]: A", "- A"),
            ("- **[99:59]** A", "- A"),
            ("- A **[99:59]**\n", "- A\n"),
            ("A [99:59], then B", "A, then B"),
            ("A [99:59] then B", "A then B"),
            ("A, [99:59].", "A."),
            ("A - [99:59]\n", "A\n"),
            ("A (see [99:59]).", "A."),
            ("Approved at [99:59].", "Approved."),
            ("A [99:59]  \nB", "A  \nB"),
            ("A [99:59]\r\nB", "A\r\nB"),
            ("- A 🟢 [99:59] 🔴", "- A 🟢 🔴"),
            ("# T [99:59]\n\nx", "# T\n\nx"),
            ("| Do it [99:59] | Bob |", "| Do it | Bob |"),
            ("|Do it[99:59]|Bob|", "|Do it|Bob|"),
            ("| [99:59] | Bob |", "| | Bob |"),
            ("| A | [99:59] | [98:59] | [12:34] |", "| A | | | [12:34] |"),
            ("- [99:59]: A **[98:59]** (see [97:59]) [12:34]", "- A [12:34]"),
        ])
    }

    /// Only a link's target belongs to the time; anything else in parentheses is
    /// the text's, also with no space before it.
    func testParenthesesRightAfterATimeStayUnlessTheyAreALinksTarget() {
        assertNotes([
            ("Budget approved [12:34](unanimously)", "Budget approved [12:34](unanimously)"),
            ("Budget approved [00:12:34](unanimously).", "Budget approved [12:34](unanimously)."),
            ("Budget approved [99:59](unanimously)", "Budget approved (unanimously)"),
            ("Fix it [12:34](#1234)", "Fix it [12:34](#1234)"),
            ("Ask [12:34](and/or) Bob", "Ask [12:34](and/or) Bob"),
            ("A [12:34](#t=754)", "A [12:34]"),
            ("A [12:34](https://example.com/a?t=754)", "A [12:34]"),
            ("A [12:34](./notes.md)", "A [12:34]"),
            ("A [12:34]()", "A [12:34]"),
            ("A [99:59](#t), B", "A, B"),
        ])
    }

    func testAListItemThatIsOnlyAMadeUpTimeGoes() {
        assertNotes([("- A\n- [99:59]\n- B", "- A\n- B"), ("  - [99:59]\n", "")])
    }

    func testOfSeveralTimesTheKnownOnesStay() {
        assertNotes([
            ("A [12:34], [99:59], [15:10]", "A [12:34], [15:10]"),
            ("A [12:34][99:59]", "A [12:34]"),
            ("A [12:34 - 99:59]", "A [12:34]"),
            ("A [12:34 - 15:10]", "A [12:34 - 15:10]"),
            ("A [12:34] and [15:10]", "A [12:34] and [15:10]"),
        ])
    }

    func testTimesThatAreContentStay() {
        assertNotes([
            ("Meeting at 14:31", "Meeting at 14:31"),
            ("Movers at [14:30].", "Movers at 14:30."),
            ("Treffen um [16:15], Aufbau [09:00], then [14:45]", "Treffen um 16:15, Aufbau 09:00, then 14:45"),
            ("**Time:** [10:20]", "**Time:** 10:20"),
            ("| Pack | [Friday 14:31] |", "| Pack | [Friday 14:31] |"),
            ("Ratio (3:1), [link](http://a:8080), [1]", "Ratio (3:1), [link](http://a:8080), [1]"),
        ])
    }

    /// A model writes "half past two" as "(14:30)": what stands in parentheses is
    /// content, whatever the transcript has at that time.
    func testNothingInParenthesesChanges() {
        let transcript = """
        [12:30] Alice: Freitag um halb drei, davor Mittag.
        [16:09] Bob: Von zehn bis elf, und das Bild sechzehn zu neun.
        """
        let notes = """
        - Treffen am Freitag (14:30)
        - Mittag (12:30)
        - Workshop (10:00-11:00), (10:00 - 11:00)
        - Format (16:09), Mischung (03:01), Frist (01:02:03)
        """
        XCTAssertEqual(NotesTimeCheck(transcript: transcript, meetingTime: nil).apply(to: notes).notes, notes)
    }

    /// A clock time that is also some line's time: a square bracket means the line.
    func testAClockTimeThatIsAlsoALinesTime() {
        let check = NotesTimeCheck(transcript: "[00:01] The movers come at 14:30.\n[14:30] Bye.", meetingTime: nil)
        XCTAssertEqual(check.apply(to: "Movers (14:30) [14:30]").notes, "Movers (14:30) [14:30]")
    }

    /// "14:20 Uhr" is not also "20 Uhr", and 98:59 is no clock time.
    func testOnlyClockTimesThatWereSaidAreContent() {
        let check = NotesTimeCheck(transcript: "[00:01] Um 14:20 Uhr, Aktenzeichen 98:59.", meetingTime: nil)
        XCTAssertEqual(check.apply(to: "A [14:20], B [20:00], C [98:59]").notes, "A 14:20, B, C")
    }

    func testThePlaceholderOfTheTemplateGoes() {
        assertNotes([("- D [MM:SS]\n", "- D\n"), ("- D [H:MM:SS]\n", "- D\n")])
    }

    func testATranscriptWithoutTimesLeavesNone() {
        let check = NotesTimeCheck(transcript: "Alice: Hello", meetingTime: nil)
        XCTAssertEqual(check.apply(to: "- A [00:01]\n- B [00:02]").notes, "- A\n- B")
    }

    // MARK: - Through the queue

    func testTheBuiltInTemplatesNotesAreCheckedBeforeTheyAreSaved() async throws {
        let notes = try await savedNotes(template: ProtocolGenerator.protocolPrompt)
        XCTAssertTrue(notes.hasPrefix("# Plan\n\n- Ship it [00:07]\n- Hire Bob\n"), notes)
        XCTAssertTrue(notes.hasSuffix("[00:07] Alice: We ship it, not [98:59]."), "the transcript itself was changed: \(notes)")
    }

    func testATemplateWithTimesOfItsOwnKeepsItsNotesAsWritten() async throws {
        let notes = try await savedNotes(template: "End each decision with its time as [MM:SS].")
        XCTAssertTrue(notes.hasPrefix("# Plan\n\n- Ship it [00:07]\n- Hire Bob [98:59]\n"), notes)
    }

    /// A copy of the built-in template asks in the same words.
    func testAnEditedCopyOfTheBuiltInTemplateIsChecked() async throws {
        let copy = ProtocolGenerator.protocolPrompt.replacingOccurrences(of: "## Open Questions", with: "## Risks")
        let notes = try await savedNotes(template: copy)
        XCTAssertTrue(notes.hasPrefix("# Plan\n\n- Ship it [00:07]\n- Hire Bob\n"), notes)
    }

    func testATemplateThatAsksForNoTimesKeepsItsNotesAsWritten() async throws {
        let notes = try await savedNotes(template: "List the agenda as [start time] topic.")
        XCTAssertTrue(notes.hasPrefix("# Plan\n\n- Ship it [00:07]\n- Hire Bob [98:59]\n"), notes)
    }

    private struct FixedNotes: ProtocolGenerating {
        func generate(
            transcript _: String, title _: String?, diarized _: Bool, meetingStartTime _: Date?, instructions _: ProtocolInstructions,
        ) -> String {
            "# Plan\n\n- Ship it [00:07]\n- Hire Bob [98:59]\n"
        }
    }

    private func savedNotes(template: String) async throws -> String {
        let dir = try makeTempDirectory(prefix: "notes_times")
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        try template.write(to: dir.appendingPathComponent("Mine.md"), atomically: true, encoding: .utf8)
        let transcript = dir.appendingPathComponent("plan.txt")
        try "[00:07] Alice: We ship it, not [98:59].".write(to: transcript, atomically: true, encoding: .utf8)
        let queue = PipelineQueue(
            engine: MockEngine(), diarizationFactory: { MockDiarization() }, protocolGeneratorFactory: { FixedNotes() },
            outputDir: dir, logDir: dir, defaultProtocolTemplateProvider: { .file(name: "Mine") },
            protocolTemplateStore: ProtocolTemplateStore(directory: dir),
        )
        queue.enqueueNotes(fromTranscripts: [transcript])
        await queue.awaitProcessing()
        return try String(contentsOf: XCTUnwrap(queue.jobs.first?.protocolPath), encoding: .utf8)
    }
}
