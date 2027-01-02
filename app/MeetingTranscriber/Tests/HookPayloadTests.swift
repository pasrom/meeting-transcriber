#if !APPSTORE
    @testable import Automation
    @testable import Core
    @testable import Pipeline
    import XCTest

    /// What a hook reads. The documented sample files are the contract: the
    /// tests compare the bytes sent with them, field by field and null by null.
    final class HookPayloadTests: XCTestCase {
        private static let folder = "/Users/me/Meetings/protocols"

        private func file(_ name: String) -> URL {
            URL(fileURLWithPath: "\(Self.folder)/\(name)")
        }

        private func date(_ text: String) throws -> Date {
            try Date(text, strategy: .iso8601.year().month().day().time(includingFractionalSeconds: true))
        }

        private func finishedMeeting(title: String = "Weekly planning", origin: MeetingTitleOrigin = .meeting) throws -> FinishedNotes {
            try FinishedNotes(
                jobID: XCTUnwrap(UUID(uuidString: "6F9619FF-8B86-4D01-B42D-00CF4FC964FF")),
                title: MeetingTitle(text: title, origin: origin),
                capture: CaptureWindow(startedAt: date("2026-01-15T10:00:03.112Z"), endedAt: date("2026-01-15T10:46:02.871Z")),
                notesPath: file("20260115_1100_weekly_planning_6f9619ff.md"),
                transcriptPath: file("20260115_1100_weekly_planning_6f9619ff.txt"),
                notesSource: file("notes"), transcriptSource: file("transcript"),
            )
        }

        /// The bytes sent, as text a failed comparison can show.
        private func sent(_ payload: HookPayload) throws -> String {
            try XCTUnwrap(String(bytes: payload.line(), encoding: .utf8))
        }

        private func sample(_ name: String) throws -> String {
            let docs = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .appendingPathComponent("../../../docs/hooks/\(name)").standardizedFileURL
            return try String(contentsOf: docs, encoding: .utf8)
        }

        // MARK: - The documented samples

        func testARecordedMeetingIsSentAsTheSampleShows() throws {
            let payload = try HookPayload(finishedMeeting(), occurredAt: date("2026-01-15T10:52:40.501Z"))

            XCTAssertEqual(try sent(payload), try sample("notes.finished.json"))
        }

        /// Everything that can be null is, and is there all the same.
        func testAnImportIsSentAsTheSampleShows() throws {
            let notes = try FinishedNotes(
                jobID: XCTUnwrap(UUID(uuidString: "0B0E3C1E-55B5-4B0D-9C65-0C6A2C4E8F10")),
                title: MeetingTitle(text: "interview", origin: .placeholder), capture: nil,
                notesPath: file("20260115_1218_interview_0b0e3c1e.md"), transcriptPath: nil,
                notesSource: file("notes"),
            )
            let payload = try HookPayload(notes, occurredAt: date("2026-01-15T11:20:09.004Z"))

            XCTAssertEqual(try sent(payload), try sample("notes.finished-import.json"))
        }

        func testAFinishedTranscriptIsSentAsTheSampleShows() throws {
            let notes = try finishedMeeting()
            let payload = try HookPayload(
                FinishedTranscript(
                    jobID: notes.jobID, title: notes.title, capture: notes.capture, path: notes.transcriptPath, text: "Hello",
                ),
                occurredAt: date("2026-01-15T10:52:40.498Z"),
            )

            XCTAssertEqual(try sent(payload), try sample("transcript.finished.json"))
            XCTAssertEqual(payload.copies.map(\.source), [.text("Hello")], "not what the file holds by then")
        }

        func testATranscriptThatIsNotKeptIsSentAsTheSampleShows() throws {
            func event(text: String?) throws -> HookPayload {
                try HookPayload(
                    FinishedTranscript(
                        jobID: XCTUnwrap(UUID(uuidString: "0B0E3C1E-55B5-4B0D-9C65-0C6A2C4E8F10")),
                        title: MeetingTitle(text: "interview", origin: .placeholder), capture: nil, path: nil, text: text,
                    ),
                    occurredAt: date("2026-01-15T11:20:09.001Z"),
                )
            }
            XCTAssertEqual(try sent(event(text: "Hello")), try sample("transcript.finished-not-kept.json"))
            XCTAssertEqual(try event(text: nil).copies, [])
        }

        /// The names in the payload are those the files get.
        func testTheCopiesAreThoseThePayloadNames() throws {
            let notes = try finishedMeeting()
            let payload = HookPayload(notes)
            XCTAssertEqual(payload.copies.map(\.file), [file("notes"), file("transcript")])

            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: payload.line()) as? [String: Any])
            let names = ["notes", "transcript"].map { (object[$0] as? [String: Any])?["input_path"] as? String }
            XCTAssertEqual(payload.copies.map(\.path), names)

            let alone = FinishedNotes(
                jobID: notes.jobID, title: notes.title, capture: nil, notesPath: notes.notesPath, transcriptPath: nil,
                notesSource: file("notes"),
            )
            XCTAssertEqual(HookPayload(alone).copies.map(\.path), ["input/notes.md"])

            let others = FinishedNotes(
                jobID: notes.jobID, title: notes.title, capture: nil, notesPath: file("a.b.markdown"), transcriptPath: file("bare"),
                notesSource: file("notes"), transcriptSource: file("transcript"),
            )
            XCTAssertEqual(HookPayload(others).copies.map(\.path), ["input/notes.markdown", "input/transcript"])
        }

        /// A file the app does not copy is named by its place alone.
        func testAFileThatIsNotCopiedHasNoInputPath() throws {
            let notes = try finishedMeeting()
            let payload = HookPayload(FinishedNotes(
                jobID: notes.jobID, title: notes.title, capture: nil, notesPath: notes.notesPath, transcriptPath: notes.transcriptPath,
            ))
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: payload.line()) as? [String: Any])

            XCTAssertEqual(payload.copies, [])
            for key in ["notes", "transcript"] {
                let file = try XCTUnwrap(object[key] as? [String: Any])
                XCTAssertTrue(file["path"] is String, key)
                XCTAssertTrue(file["input_path"] is NSNull, key)
            }
        }

        private func finishedRecording(_ outcome: FinishedRecording.Outcome, title: MeetingTitle) throws -> FinishedRecording {
            try FinishedRecording(
                title: title, appName: "Microsoft Teams",
                capture: CaptureWindow(startedAt: date("2026-01-15T10:00:03.112Z"), endedAt: date("2026-01-15T10:46:02.871Z")),
                outcome: outcome,
            )
        }

        /// The sample with the ID of `payload`, which is new for every event.
        private func recordingSample(_ name: String, for payload: HookPayload) throws -> String {
            let sample = try sample(name)
            let object = try JSONSerialization.jsonObject(with: Data(sample.utf8)) as? [String: Any]
            return try sample.replacingOccurrences(of: XCTUnwrap(object?["event_id"] as? String), with: payload.eventID)
        }

        func testAProcessedRecordingIsSentAsTheSampleShows() throws {
            let job = try XCTUnwrap(UUID(uuidString: "6F9619FF-8B86-4D01-B42D-00CF4FC964FF"))
            let payload = try HookPayload(
                finishedRecording(.queued(jobID: job), title: MeetingTitle(text: "Weekly planning", origin: .meeting)),
                occurredAt: date("2026-01-15T10:46:14.020Z"),
            )
            XCTAssertEqual(try sent(payload), try recordingSample("recording.finished.json", for: payload))
        }

        func testARecordOnlyRecordingIsSentAsTheSampleShows() throws {
            func track(_ kind: String) -> URL {
                URL(fileURLWithPath: "/Users/me/Meetings/recordings/20260115_110003_\(kind)")
            }
            let output = RecordOnlyOutput(mix: track("mix.wav"), app: nil, mic: track("mic.wav"), sidecar: track("meta.json"))
            let payload = try HookPayload(
                finishedRecording(.recordOnly(output), title: MeetingTitle(text: "Teams Call", origin: .placeholder)),
                occurredAt: date("2026-01-15T10:46:14.020Z"),
            ) { _ in true }
            XCTAssertEqual(try sent(payload), try recordingSample("recording.finished-record-only.json", for: payload))
            XCTAssertEqual(payload.copies.map(\.file), [output.mix, track("mic.wav"), output.sidecar])
            XCTAssertEqual(payload.copies.map(\.mayBeCloned), [true, true, true])
        }

        /// The app may read what the link leads to, and the hook may not.
        func testALinkInThePlaceOfAFileIsNotCopied() throws {
            let dir = try makeTempDirectory(prefix: "hook_payload").withoutLinks
            func file(_ name: String) throws -> URL {
                let url = dir.appendingPathComponent(name)
                try Data(name.utf8).write(to: url)
                return url
            }
            let sidecar = dir.appendingPathComponent("meta.json")
            try FileManager.default.createSymbolicLink(at: sidecar, withDestinationURL: file("foreign"))
            let output = try RecordOnlyOutput(mix: file("mix.wav"), app: nil, mic: nil, sidecar: sidecar)

            let payload = try HookPayload(finishedRecording(.recordOnly(output), title: MeetingTitle(text: "a", origin: .meeting)))

            XCTAssertEqual(payload.copies.map(\.file), [output.mix])
        }

        /// A file on another volume, say: the hook gets its place, and the
        /// copies of the others.
        func testAFileThatCannotBeCopiedHasNoInputPath() throws {
            func file(_ name: String) -> URL {
                URL(fileURLWithPath: "/rec/\(name)")
            }
            let output = RecordOnlyOutput(mix: file("mix.wav"), app: nil, mic: nil, sidecar: file("meta.json"))
            let payload = try HookPayload(
                finishedRecording(.recordOnly(output), title: MeetingTitle(text: "a", origin: .meeting)),
            ) { $0.file?.pathExtension == "json" }
            XCTAssertEqual(payload.copies.map(\.path), ["input/sidecar.json"])
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: payload.line()) as? [String: Any])
            let files = try XCTUnwrap((object["recording"] as? [String: Any])?["files"] as? [String: [String: Any]])
            XCTAssertEqual(files["mix"]?["path"] as? String, "/rec/mix.wav")
            XCTAssertTrue(files["mix"]?["input_path"] is NSNull)
            XCTAssertEqual(files["sidecar"]?["input_path"] as? String, "input/sidecar.json")
        }

        func testEveryFinishedRecordingHasAnIDOfItsOwn() throws {
            let recording = try finishedRecording(.queued(jobID: UUID()), title: MeetingTitle(text: "a", origin: .meeting))
            XCTAssertNotEqual(HookPayload(recording).eventID, HookPayload(recording).eventID)
        }

        // MARK: - One line

        /// For every reader: some split text at any of Unicode's line breaks
        /// (Python's `splitlines`), or at U+2028 and U+2029 (Node's `readline`).
        func testThePayloadIsOneLineWhateverTheTitleHolds() throws {
            let breaks = "\n\r\u{B}\u{C}\u{1C}\u{1D}\u{1E}\u{85}\u{2028}\u{2029}"
            let title = "Plan \"B\"\(breaks)second line\t\\ $(id) `id` \u{1F600}\u{2028}\u{301}\u{E9}\u{2026}end"
            let line = try HookPayload(finishedMeeting(title: title)).line()

            XCTAssertEqual(line.last, UInt8(ascii: "\n"))
            let text = try XCTUnwrap(String(bytes: line, encoding: .utf8))
            let separators = Set(breaks.unicodeScalars)
            XCTAssertEqual(text.unicodeScalars.filter(separators.contains), ["\n"])
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: line) as? [String: Any])
            let meeting = try XCTUnwrap(object["meeting"] as? [String: Any])
            XCTAssertEqual((meeting["title"] as? String).map { Array($0.unicodeScalars) }, Array(title.unicodeScalars))
        }

        // MARK: - Identity

        func testARepeatedEventKeepsItsIDAndAnotherJobGetsItsOwn() throws {
            let notes = try finishedMeeting()
            let first = try HookPayload(notes, occurredAt: date("2026-01-15T10:52:40.501Z"))
            let again = HookPayload(notes)
            let other = HookPayload(FinishedNotes(
                jobID: UUID(), title: notes.title, capture: nil, notesPath: notes.notesPath, transcriptPath: nil,
            ))

            XCTAssertEqual(first.eventID, again.eventID)
            XCTAssertNotEqual(first.eventID, other.eventID)
        }

        /// `/v1` answers with the same spelling, so a hook can ask it.
        func testTheJobIsSpelledAsInTheAutomationAPI() {
            let job = PipelineJob(meetingTitle: "Standup", appName: "Teams", mixPath: nil, appPath: nil, micPath: nil, micDelay: 0)
            let notes = FinishedNotes(
                jobID: job.id, title: MeetingTitle(text: "Standup", origin: .meeting), capture: nil,
                notesPath: file("a.md"), transcriptPath: nil,
            )
            XCTAssertEqual(HookPayload(notes).jobID, JobStatusDTO(job: job).jobID)
        }

        // MARK: - Title

        func testTheTitleGoesWithoutTheAccountAndAMadeUpOneNotAtAll() throws {
            let account = try finishedMeeting(title: "Weekly \"planning\" | Contoso | user@contoso.com")
            XCTAssertEqual(HookPayload(account).title, "Weekly \"planning\"")

            let madeUp = try finishedMeeting(title: "Teams Call", origin: .placeholder)
            XCTAssertNil(HookPayload(madeUp).title)
        }

        // MARK: - Times

        /// Every millisecond comes out as it is, not cut to the one before.
        func testTimesKeepTheirMilliseconds() {
            for millisecond in 0 ..< 1000 {
                let date = Date(timeIntervalSince1970: 1_768_473_972 + Double(millisecond) / 1000)
                XCTAssertEqual(HookFormat.timestamp(date), String(format: "2026-01-15T10:46:12.%03dZ", millisecond))
            }
        }

        func testATimeRoundsIntoTheNextSecond() {
            XCTAssertEqual(HookFormat.timestamp(Date(timeIntervalSince1970: 1_768_473_972.9996)), "2026-01-15T10:46:13.000Z")
        }
    }

    private extension HookFileCopy {
        var file: URL? {
            if case let .file(url) = source { url } else { nil }
        }
    }
#endif
