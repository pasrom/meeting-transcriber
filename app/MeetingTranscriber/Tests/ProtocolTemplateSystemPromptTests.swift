@testable import MeetingTranscriber
@testable import ProtocolGen
import XCTest

/// The system prompt a provider receives for the built-in template, spelled
/// out in full, so that nothing reaches or leaves it unnoticed.
final class ProtocolTemplateSystemPromptTests: XCTestCase {
    private static let zurich = TimeZone(identifier: "Europe/Zurich") ?? .gmt

    /// 2026-08-21 13:28 in Zurich.
    private static let meetingStart = Date(timeIntervalSince1970: 1_787_311_680)

    private static let meetingContext = """
    Meeting metadata:
    Date: 2026-08-21
    Time: 13:28
    The date and time above are authoritative. Interpret relative time expressions
    in the transcript relative to this meeting date. Do not rely on the model's
    assumed current date.


    """

    private static let diarizationNote = """


    Note: Each line of the transcript reads "[MM:SS] Speaker: text". The label between \
    the timestamp and the first colon says who is speaking:
    - A name: a recognized or named speaker
    - SPEAKER_0, SPEAKER_1, ...: speakers told apart but not named. A leading R_ means \
    heard in the call audio, M_ heard on the local microphone: R_SPEAKER_0 and \
    M_SPEAKER_0 are two people.
    - Me: the person who recorded the meeting
    - Remote: the other participants, not told apart; it can be several people
    - UNKNOWN: a speaker that was not identified

    Unless the instructions above say otherwise, name people by these labels, written \
    as they stand in the transcript, so that a reader can find the line again. A label \
    says only who spoke the line: do not credit a line to another speaker. It does not \
    say who owns a task: a task can be given to someone else, or have no owner. This \
    note changes how people are named, not what the notes contain: keep every decision, \
    task and open question the instructions above ask for, also a task without an owner, \
    and mark a missing owner as open.


    """

    private static func builtInBody(date: String, time: String) -> String {
        """
        You are a professional meeting minute taker.
        Create a structured meeting protocol in German from the following transcript.

        Return ONLY the finished Markdown document - no explanations, no introduction,
        no comments before or after.

        Use exactly this structure:

        # Meeting Protocol - [Meeting Title]
        **Date:** \(date)
        **Time:** \(time)

        ---

        ## Summary
        [3-5 sentence summary of the meeting]

        ## Participants
        - [Name 1]
        - [Name 2]

        ## Topics Discussed

        ### [Topic 1]
        [What was discussed]

        ### [Topic 2]
        [What was discussed]

        ## Decisions
        - [Decision 1] [MM:SS]
        - [Decision 2] [MM:SS]

        ## Tasks
        | Task | Responsible | Deadline | Priority |
        |------|-------------|----------|----------|
        | [Description] [MM:SS] | [Name] | [Date or open] | 🔴 high / 🟡 medium / 🟢 low |

        ## Open Questions
        - [Question 1]
        - [Question 2]

        In Decisions and Tasks, end each decision and each task description with the time of the
        transcript line it comes from, copied exactly from the start of that line, in square
        brackets. Give no time when no line fits. Write times nowhere else.

        Do NOT include the full transcript in the output.

        ---
        Transcript:
        """
    }

    func testTheBuiltInTemplateSendsExactlyThisPrompt() {
        let withStart = Self.meetingContext + Self.builtInBody(date: "2026-08-21", time: "13:28")
        let withoutStart = Self.builtInBody(date: "Unknown", time: "Unknown")
        let cases: [(name: String, diarized: Bool, start: Date?, expected: String)] = [
            ("start, plain", false, Self.meetingStart, withStart),
            ("start, diarized", true, Self.meetingStart, withStart + Self.diarizationNote),
            ("no start, plain", false, nil, withoutStart),
            ("no start, diarized", true, nil, withoutStart + Self.diarizationNote),
        ]
        for testCase in cases {
            let prompt = ProtocolGenerator.buildSystemPrompt(
                diarized: testCase.diarized,
                language: "German",
                meetingStartTime: testCase.start,
                instructions: ProtocolInstructions(template: ProtocolGenerator.protocolPrompt),
                timeZone: Self.zurich,
            )
            XCTAssertEqual(prompt, testCase.expected, testCase.name)
        }
    }

    /// A template of the user's own takes the built-in one's place, with the
    /// same placeholders filled in and the same meeting context before it.
    func testAUserTemplateReplacesTheBuiltInAndHasItsPlaceholdersFilled() {
        let prompt = ProtocolGenerator.buildSystemPrompt(
            diarized: false, language: "German", meetingStartTime: Self.meetingStart,
            instructions: ProtocolInstructions(template: "Board notes in {LANGUAGE} for {MEETING_DATE} at {MEETING_TIME}."),
            timeZone: Self.zurich,
        )

        XCTAssertEqual(prompt, Self.meetingContext + "Board notes in German for 2026-08-21 at 13:28.")
    }
}
