import Foundation
@testable import Pipeline
import XCTest

final class MeetingNotesFrontmatterTests: XCTestCase {
    private let utc = TimeZone(identifier: "UTC") ?? .current
    /// 2026-12-01 14:05 UTC.
    private let start = Date(timeIntervalSince1970: 1_796_133_900)

    func testWritesEveryKnownKey() {
        let frontmatter = MeetingNotesFrontmatter(
            start: start, durationSeconds: 45 * 60 + 20, app: "Microsoft Teams", speakers: ["Speaker A", "Speaker B"],
        )

        XCTAssertEqual(frontmatter.block(in: utc), """
        ---
        date: 2026-12-01
        start: "14:05"
        duration_minutes: 45
        app: "Microsoft Teams"
        speakers:
          - "Speaker A"
          - "Speaker B"
        ---


        """)
    }

    /// An import has no meeting start and no meeting app behind it.
    func testLeavesOutWhatTheAppDoesNotKnow() {
        let frontmatter = MeetingNotesFrontmatter(start: nil, durationSeconds: 90, app: "File", speakers: [])

        XCTAssertEqual(frontmatter.block(in: utc), "---\nduration_minutes: 2\n---\n\n")
    }

    func testWritesNothingWhenNoKeyIsKnown() {
        for app in ["File", "Transcript", "Unknown", "Microphone"] {
            let frontmatter = MeetingNotesFrontmatter(start: nil, durationSeconds: nil, app: app, speakers: [])
            XCTAssertNil(frontmatter.block(in: utc), app)
        }
    }

    /// A recording shorter than half a minute still lasted a minute, not zero.
    func testAShortRecordingCountsAsOneMinute() {
        let frontmatter = MeetingNotesFrontmatter(start: nil, durationSeconds: 12, app: nil, speakers: [])

        XCTAssertEqual(frontmatter.block(in: utc), "---\nduration_minutes: 1\n---\n\n")
    }

    /// Names come from the speaker database and the meeting app, so they can
    /// hold anything YAML would read as syntax.
    func testQuotesNamesSoYAMLReadsThemAsText() {
        let frontmatter = MeetingNotesFrontmatter(
            start: nil, durationSeconds: nil, app: nil, speakers: [#"Speaker "A": lead\x"#, "Speaker\nB"],
        )

        XCTAssertEqual(
            frontmatter.block(in: utc),
            "---\nspeakers:\n  - \"Speaker\\nB\"\n  - \"Speaker \\\"A\\\": lead\\\\x\"\n---\n\n",
        )
    }

    /// Strict YAML parsers reject a file that holds some of these as they are.
    func testEscapesControlCharacters() {
        let frontmatter = MeetingNotesFrontmatter(
            start: nil, durationSeconds: nil, app: "A\u{1F}\u{7F}\u{80}\u{9F}\u{A0}B", speakers: [],
        )

        XCTAssertEqual(frontmatter.block(in: utc), "---\napp: \"A\\x1F\\x7F\\x80\\x9F\u{A0}B\"\n---\n\n")
    }

    func testDropsUnnamedSpeakersAndRepeats() {
        let frontmatter = MeetingNotesFrontmatter(
            start: nil, durationSeconds: nil, app: nil, speakers: ["SPEAKER_0", "Speaker A", "Speaker A", "unknown 2"],
        )

        XCTAssertEqual(frontmatter.block(in: utc), "---\nspeakers:\n  - \"Speaker A\"\n---\n\n")
    }

    func testRemovingGivesBackTheNotes() throws {
        let notes = "# Meeting Protocol - Sync\n\n---\n\n## Full Transcript\n\nHello\n"
        let block = try XCTUnwrap(
            MeetingNotesFrontmatter(start: start, durationSeconds: 60, app: "Zoom", speakers: ["Speaker A"]).block(in: utc),
        )

        XCTAssertEqual(MeetingNotesFrontmatter.removing(from: block + notes), notes)
        XCTAssertEqual(MeetingNotesFrontmatter.removing(from: notes), notes)
    }

    func testReadsTheDurationOfTheJobsAudio() throws {
        let dir = try makeTempDirectory(prefix: "notes-frontmatter-duration")
        let audio = try createTestAudioFile(in: dir)

        XCTAssertEqual(try XCTUnwrap(MeetingNotesFrontmatter.audioDuration(of: audio)), 0.5, accuracy: 0.001)
        XCTAssertNil(MeetingNotesFrontmatter.audioDuration(of: dir.appendingPathComponent("missing.wav")))
    }
}
