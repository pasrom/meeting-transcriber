#if !APPSTORE
    @testable import Automation
    @testable import Core
    @testable import MeetingTranscriber
    import XCTest

    /// What the window says about the ready-made hooks, held against the scripts,
    /// and what counts as sending more.
    final class BuiltInHookTextTests: XCTestCase {
        private static let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../..").standardizedFileURL
        private static let scripts = repository.appendingPathComponent("bundled-hooks", isDirectory: true)
        private let notes = HookPayload.Event.notesFinished.rawValue
        private let recording = HookPayload.Event.recordingFinished.rawValue

        // swiftlint:disable:next implicitly_unwrapped_optional
        private var dir: URL!

        override func setUpWithError() throws {
            try super.setUpWithError()
            dir = try makeTempDirectory(prefix: "built_in_text").withoutLinks
            for name in ["tmp", "home", "Notes"] {
                try FileManager.default.createDirectory(at: file(name), withIntermediateDirectories: true)
            }
            try Data("# Notes\n".utf8).write(to: file("notes.md"))
            try Data("Speaker A: Hello\n".utf8).write(to: file("transcript.txt"))
            try Data("sound of a meeting".utf8).write(to: file("mix.wav"))
        }

        override func tearDownWithError() throws {
            if let dir { try? FileManager.default.removeItem(at: dir) }
            try super.tearDownWithError()
        }

        private func file(_ name: String) -> URL {
            dir.appendingPathComponent(name)
        }

        private func webhook(
            _ url: String = "https://a",
            notes: Bool = false,
            transcript: Bool = false,
            events: Set<String> = ["notes.finished"],
        ) -> BuiltInHookDraft {
            var draft = BuiltInHookDraft(.webhook)
            draft.destination = HookDestination(url: url, secret: "s3cret")
            (draft.includesNotes, draft.includesTranscript) = (notes, transcript)
            draft.events = events
            return draft
        }

        /// Runs the shipped script with a sample of `docs/hooks/`.
        private func run(_ draft: BuiltInHookDraft, _ sample: String, as hook: BuiltInHook? = nil) async throws -> HookRun {
            try await run(draft, input: Data(contentsOf: Self.repository.appendingPathComponent("docs/hooks/\(sample).json")), as: hook)
        }

        /// - Parameter hook: the same one again, which knows what it has done.
        private func run(_ draft: BuiltInHookDraft, input: Data, as hook: BuiltInHook? = nil) async -> HookRun {
            let keychain = StandInKeychain()
            keychain["hook"] = draft.target?.entry
            let program = BuiltInHookProgram(
                hook ?? BuiltInHook(draft.settings, events: draft.events),
                destination: StoredAPIKey(account: "hook", store: APIKeyStore(keychain: keychain.access)),
            )
            let runner = HookRunner(timeout: 60, temporaryFolder: file("tmp"), scripts: Self.scripts, home: file("home").path)
            return await runner.run(.builtIn(program), input: input, copies: [
                HookFileCopy(path: "input/notes.md", source: file("notes.md"), label: "notes file"),
                HookFileCopy(path: "input/transcript.txt", source: file("transcript.txt"), label: "transcript"),
                HookFileCopy(path: "input/mix.wav", source: file("mix.wav"), label: "recording"),
            ])
        }

        // MARK: - Consent

        /// The names of everything in `json` that is not null.
        private func fields(_ json: Any, _ name: String = "") -> Set<String> {
            if let object = json as? [String: Any] {
                return object.reduce(into: []) { $0.formUnion(fields($1.value, name.isEmpty ? $1.key : "\(name).\($1.key)")) }
            }
            return json is NSNull ? [] : [name]
        }

        /// For every sample of `docs/hooks/` and every position of the switches:
        /// each field the script sends has its words in the text, and the text names
        /// no content that is not sent.
        func testTheConsentNamesEverythingTheWebhookSends() async throws {
            let words = [
                "meeting.title": "the title of the meeting", "capture.started_at": "when the recording began and ended",
                "capture.ended_at": "when the recording began and ended", "occurred_at": "the time of the event",
                "event_id": "numbers for the event", "job_id": "the job", "payload_version": "the format", "hook_api_version": "the format",
                "recording.app_name": "the name of the recorded app or microphone", "recording.mode": "whether the app transcribes it",
            ]
            let samples = try FileManager.default.contentsOfDirectory(atPath: Self.repository.appendingPathComponent("docs/hooks").path)
                .filter { $0.hasSuffix(".json") }.map { String($0.dropLast(5)) }
                .filter { sample in BuiltInHookKind.webhook.events.contains { sample.hasPrefix($0) } }
            XCTAssertEqual(samples.count, 4, "test premise")
            let receiver = try WebhookReceiver()
            defer { receiver.stop() }
            for sample in samples {
                let event = sample.hasPrefix(notes) ? notes : recording
                for (withNotes, withTranscript) in [(false, false), (true, false), (false, true), (true, true)] {
                    let draft = webhook(receiver.url, notes: withNotes, transcript: withTranscript, events: [event])
                    let run = try await run(draft, sample)
                    XCTAssertEqual(run.outcome, .succeeded, run.errorOutput)
                    let json = try XCTUnwrap(receiver.requests.last).json()
                    let sent = fields(json)
                    let text = BuiltInHookConsentText(draft).paragraphs.joined(separator: "\n")
                    let what = "\(sample) \(withNotes) \(withTranscript)"
                    XCTAssertTrue(sent.isSuperset(of: ["event", "event_id", "occurred_at"]), "test premise: \(sent)")
                    for field in sent.subtracting(["event", "notes.text", "transcript.text"]) {
                        let word = try XCTUnwrap(words[field], "\(what): the text does not know \(field)")
                        XCTAssertTrue(text.contains(word), "\(what): \(field)")
                    }
                    XCTAssertEqual(text.contains("When meeting notes are saved: "), event == notes, what)
                    XCTAssertEqual(text.contains("When a recording is finished: "), event == recording, what)
                    XCTAssertTrue(text.contains("What a meeting does not have is left empty"), what)
                    XCTAssertEqual(text.contains("the full text of the notes"), sent.contains("notes.text"), what)
                    // The app does not give a hook every file, and then the text is null.
                    let hasTranscript = sample == "notes.finished"
                    XCTAssertEqual(sent.contains("transcript.text"), withTranscript && hasTranscript, what)
                    XCTAssertEqual(text.contains("the full transcript"), withTranscript && event == notes, what)
                    XCTAssertEqual(text.contains("as far as the app gives"), event == notes && (withNotes || withTranscript), what)
                    XCTAssertEqual(text.contains("is not sent with these settings"), event == recording || !(withNotes || withTranscript), what)
                }
            }
            // "Audio and the places of files on this Mac are never sent."
            for request in receiver.requests {
                let body = try XCTUnwrap(String(bytes: request.body, encoding: .utf8))
                XCTAssertFalse(body.contains("/Users/") || body.contains("input/") || body.contains("sound of a meeting"), body)
                XCTAssertEqual(request.headers["authorization"], "Bearer s3cret", "a secret goes along every time")
            }
        }

        func testBothEventsHaveAParagraph() {
            let text = BuiltInHookConsentText(webhook(events: [notes, recording]))
            let beginnings = ["When meeting notes are saved: ", "When a recording is finished: ", "What a meeting does not have", "The text of the notes"]
            XCTAssertGreaterThan(text.paragraphs.count, beginnings.count)
            for (paragraph, beginning) in zip(text.paragraphs, beginnings) {
                XCTAssertTrue(paragraph.hasPrefix(beginning), paragraph)
            }
        }

        /// "One that is there is never changed", the transcript only when it is
        /// turned on, and what Obsidian gets on top.
        func testTheConsentSaysWhatTheFolderHooksWrite() async throws {
            // The day it was where this runs, like the script: far west it is the 14th.
            let began = try Date("2026-01-15T10:00:03Z", strategy: .iso8601)
            let day = began.formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day())
            for kind in [BuiltInHookKind.copyNotes, .obsidian] {
                for transcript in [false, true] {
                    let folder = file("\(kind)-\(transcript)")
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
                    var draft = BuiltInHookDraft(kind)
                    (draft.folder, draft.includesTranscript) = (folder.path, transcript)
                    let text = BuiltInHookConsentText(draft).paragraphs
                    let first = try await run(draft, "notes.finished")
                    XCTAssertEqual(first.outcome, .succeeded, first.errorOutput)
                    let files = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
                    XCTAssertEqual(files.count, kind == .copyNotes && transcript ? 2 : 1, "\(kind)")
                    let words = text.joined(separator: "\n")
                    XCTAssertEqual(words.contains("and the transcript if the app keeps one"), files.count == 2)
                    XCTAssertEqual(words.contains("The transcript is not copied"), kind == .copyNotes && !transcript)
                    for part in [
                        "the title of the meeting", "which can name people", "same content", "not written again",
                        "One that is there is never changed",
                        "a number.",
                        "if the folder is on a server, or is synced", "whoever runs that gets the files",
                        "small marker files in ~/.local/state/meeting-transcriber-hooks. They contain nothing about the meeting.",
                    ] {
                        XCTAssertTrue(words.contains(part), "\(kind): \(part)")
                    }
                    if kind == .obsidian {
                        XCTAssertEqual(files, ["\(day) Weekly planning.md"], "named after date and title")
                        let note = try String(contentsOf: folder.appendingPathComponent(files[0]), encoding: .utf8)
                        XCTAssertTrue(note.hasPrefix("---\ntitle: \"Weekly planning\"\ndate: \(day)\nsource: \"Meeting Transcriber\"\n---\n"), note)
                        for part in [
                            "a note named after the date and the title",
                            "it adds the title, the date and \u{201C}Meeting Transcriber\u{201D} as the source",
                        ] {
                            XCTAssertTrue(words.contains(part), part)
                        }
                    } else {
                        XCTAssertTrue(files.allSatisfy { $0.hasPrefix("20260115_1100_weekly_planning_") }, "the names the app gave them: \(files)")
                        XCTAssertTrue(words.contains("The files keep the names the app gave them, adjusted where"))
                        XCTAssertTrue(words.contains("or that of an imported file"))
                    }

                    let taken = folder.appendingPathComponent(files[0])
                    try Data("mine".utf8).write(to: taken)
                    let second = try await run(draft, "notes.finished")
                    XCTAssertEqual(second.outcome, .succeeded, second.errorOutput)
                    XCTAssertEqual(try String(contentsOf: taken, encoding: .utf8), "mine")
                    let more = try FileManager.default.contentsOfDirectory(atPath: folder.path)
                    XCTAssertTrue(more.contains { $0.contains(" 2.") }, "the new one gets a number: \(more)")
                }
            }
            // The marker files hold nothing of a meeting.
            let state = file("home/.local/state/meeting-transcriber-hooks")
            let markers = try FileManager.default.subpathsOfDirectory(atPath: state.path)
            XCTAssertGreaterThan(markers.count, 4, "test premise")
            for marker in markers.map({ state.appendingPathComponent($0) }) where !marker.hasDirectoryPath {
                let attributes = try FileManager.default.attributesOfItem(atPath: marker.path)
                guard attributes[.type] as? FileAttributeType == .typeRegular else { continue }
                let content = try String(contentsOf: marker, encoding: .utf8)
                XCTAssertTrue(content.allSatisfy(\.isNumber), content)
            }
        }

        /// The two stay together, so the notes are written again with the number of
        /// a transcript that is another one.
        func testNotesWithAnotherTranscriptAreWrittenAgain() async throws {
            var draft = BuiltInHookDraft(.copyNotes)
            (draft.folder, draft.includesTranscript) = (file("Notes").path, true)
            let first = try await run(draft, "notes.finished")
            XCTAssertEqual(first.outcome, .succeeded, first.errorOutput)
            try FileManager.default.removeItem(at: file("home/.local"))
            try Data("Speaker A: Something else\n".utf8).write(to: file("transcript.txt"))
            let second = try await run(draft, "notes.finished")
            XCTAssertEqual(second.outcome, .succeeded, second.errorOutput)
            let files = try FileManager.default.contentsOfDirectory(atPath: draft.folder)
            XCTAssertEqual(files.count, 4, "\(files)")
            let text = BuiltInHookConsentText(draft).paragraphs.joined(separator: "\n")
            XCTAssertTrue(text.contains("not written again if both are there with the same content"))
            XCTAssertTrue(text.contains("If another file has such a name, new files get a number."))
            draft.includesTranscript = false
            XCTAssertFalse(BuiltInHookConsentText(draft).paragraphs.joined().contains("both"))
        }

        /// The notes were copied and the transcript was not. When it is tried again,
        /// only that is new.
        func testATranscriptThatIsTriedAgainAloneGetsANumber() async throws {
            var draft = BuiltInHookDraft(.copyNotes)
            (draft.folder, draft.includesTranscript) = (file("Notes").path, true)
            let hook = BuiltInHook(draft.settings, events: draft.events)
            let first = try await run(draft, "notes.finished", as: hook)
            XCTAssertEqual(first.outcome, .succeeded, first.errorOutput)
            // The note that the notes are done has their number in it, the other nothing.
            let state = file("home/.local/state/meeting-transcriber-hooks")
            let empty = try FileManager.default.subpathsOfDirectory(atPath: state.path).map(state.appendingPathComponent).filter { note in
                try note.lastPathComponent != "lock" && !note.hasDirectoryPath && Data(contentsOf: note).isEmpty
            }
            XCTAssertEqual(empty.count, 1, "test premise")
            try FileManager.default.removeItem(at: XCTUnwrap(empty.first))
            let folder = file("Notes")
            let transcript = try XCTUnwrap(FileManager.default.contentsOfDirectory(atPath: folder.path).first { !$0.hasSuffix(".md") })
            try Data("mine".utf8).write(to: folder.appendingPathComponent(transcript))
            let second = try await run(draft, "notes.finished", as: hook)
            XCTAssertEqual(second.outcome, .succeeded, second.errorOutput)
            let files = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            XCTAssertEqual(files.count, 3, "\(files)")
            let numbered = files.filter { $0.contains(" 2.") }
            XCTAssertEqual(numbered, [transcript.replacingOccurrences(of: ".txt", with: " 2.txt")])
            XCTAssertEqual(
                try Data(contentsOf: folder.appendingPathComponent(XCTUnwrap(numbered.first))), try Data(contentsOf: file("transcript.txt")),
            )
        }

        /// The notes of an imported file, whose name has characters no folder takes.
        func testAnotherNameAndTheSameContent() async throws {
            var draft = BuiltInHookDraft(.copyNotes)
            draft.folder = file("Notes").path
            let event = #"{"event":"notes.finished","event_id":"1","hook_api_version":"0.1.0","meeting":{"title":null},"#
                + #""notes":{"input_path":"input/notes.md","path":"/a/interview: 1.md"},"transcript":{"input_path":null,"path":null}}"#
            func files() throws -> [String] {
                try FileManager.default.contentsOfDirectory(atPath: draft.folder)
            }
            let first = await run(draft, input: Data(event.utf8))
            XCTAssertEqual(first.outcome, .succeeded, first.errorOutput)
            XCTAssertEqual(try files(), ["interview 1.md"], "adjusted, and without a date")
            let second = await run(draft, input: Data(event.replacingOccurrences(of: #"_id":"1""#, with: #"_id":"2""#).utf8))
            XCTAssertEqual(second.outcome, .succeeded, second.errorOutput)
            XCTAssertEqual(try files(), ["interview 1.md"], "the same content is not written again")
        }

        func testTheHeadingNamesTheServerAlone() {
            for (url, host) in [
                ("https://hooks.example.com/T0K3N?a=b", "hooks.example.com"), (" https://a.example.com:8443#x\n", "a.example.com:8443"),
                ("http://[::1]:80/a", "[::1]:80"), ("hooks.example.com", nil), ("", nil),
            ] {
                XCTAssertEqual(webhook(url).host, host, url)
            }
            XCTAssertEqual(BuiltInHookConsentText(webhook("https://a.example.com/T0K3N")).title, "This sends data about your meetings to a.example.com")
        }

        // MARK: - More than before

        func testWhatGoesBeyondWhatWasAgreed() {
            let both: Set = [notes, recording]
            let plain = webhook()
            var newSecret = plain
            newSecret.destination.secret = "other"
            let cases: [(String, BuiltInHookDraft, BuiltInHookDraft, Bool)] = [
                ("nothing changed", plain, plain, false),
                ("another secret", plain, newSecret, false),
                ("another address", plain, webhook("https://b"), true),
                ("the same address in other bytes", webhook("https://a/\u{E9}"), webhook("https://a/e\u{301}"), true),
                ("the notes as well", plain, webhook(notes: true), true),
                ("the transcript as well", webhook(notes: true), webhook(notes: true, transcript: true), true),
                ("the transcript instead", webhook(notes: true), webhook(transcript: true), true),
                ("less text", webhook(notes: true, transcript: true), webhook(notes: true), false),
                ("another event", plain, webhook(events: both), true),
                ("one event less", webhook(events: both), plain, false),
                // The text went with one event only, and now that one is back.
                ("a text that comes back with its event", webhook(notes: true, events: [recording]), webhook(notes: true, events: both), true),
            ]
            for (name, before, after, goesBeyond) in cases {
                XCTAssertEqual(after.goesBeyond(before), goesBeyond, name)
            }
            var folder = BuiltInHookDraft(.copyNotes)
            folder.folder = "/a"
            var other = folder
            other.folder = "/b"
            XCTAssertTrue(other.goesBeyond(folder))
            other = folder
            other.includesTranscript = true
            XCTAssertTrue(other.goesBeyond(folder))
            XCTAssertFalse(folder.goesBeyond(other))
        }

        /// What comes along when an address is pasted.
        func testTheSpaceAroundAnAddressIsCutOff() {
            var draft = webhook(" https://a.example.com \n")
            draft.destination.secret = "s3cret\n"
            XCTAssertNil(draft.problem)
            XCTAssertEqual(draft.target, HookDestination(url: "https://a.example.com", secret: "s3cret"))
            draft.events = []
            XCTAssertEqual(draft.problem, .events)
            XCTAssertNil(draft.testProblem)
        }

        /// What the settings refuse has to be in the sentence that says why.
        func testTheProblemsNameWhatIsRefused() {
            let long = String(repeating: "a", count: 4097)
            for (address, word) in [
                ("https://a\\b", "backslashes"), ("https://a b", "spaces"), ("https://a\"b", "quotation marks"), ("https://me@a", "user name"),
                ("http://a", "https://"), ("https://a/" + long, "4096 bytes"),
            ] {
                XCTAssertEqual(webhook(address).problem, .address, word)
                XCTAssertTrue(BuiltInHookText.problem(.address).contains(word), word)
            }
            for (folder, word) in [
                ("/a ", "ends with a space"),
                ("/a\nb", "line break"),
                ("/a\tb", "tab"),
                ("/a/..", "\u{201C}..\u{201D}"),
                ("/" + long, "4096 bytes"),
            ] {
                var draft = BuiltInHookDraft(.obsidian)
                draft.folder = folder
                XCTAssertEqual(draft.problem, .folder, word)
                XCTAssertTrue(BuiltInHookText.problem(.folder).contains(word), word)
            }
        }

        // MARK: - The list

        func testTheRowNamesTheFolderAndNeitherPathNorAddress() {
            func row(_ settings: BuiltInHookSettings, _ events: Set<String>) -> String {
                BuiltInHookText.row(BuiltInHook(settings, events: events))
            }
            XCTAssertEqual(
                row(.copyNotes(folder: "/Users/me/Meeting notes", transcript: true), [notes]),
                "Folder \u{201C}Meeting notes\u{201D} \u{B7} notes and transcript \u{B7} when meeting notes are saved",
            )
            XCTAssertEqual(row(.obsidian(folder: "/a/B\nC\u{202E}D"), [notes]), "Folder \u{201C}B C D\u{201D} \u{B7} when meeting notes are saved")
            XCTAssertEqual(
                row(.webhook(notes: false, transcript: false), [notes, recording]),
                "Title and times, no text \u{B7} when a recording is finished and when meeting notes are saved",
            )
            XCTAssertEqual(row(.webhook(notes: true, transcript: false), [notes]), "Title, times and text of the notes \u{B7} when meeting notes are saved")
        }

        // MARK: - Failures

        /// With the shipped script, from its failure to the advice.
        func testAKnownFailureHasAdvice() async throws {
            for (status, advice) in [(401, "Check the secret under Edit"), (302, "The server sends to another address"), (404, "Check the address")] {
                let receiver = try WebhookReceiver(status: status)
                defer { receiver.stop() }
                let run = try await run(webhook(receiver.url), "notes.finished")
                let reason = HookFailureReason.text(run, of: .webhook)
                XCTAssertEqual(reason, "the server answered HTTP \(status), so this was not tried again")
                XCTAssertTrue(try XCTUnwrap(HookFailureReason.advice(for: reason)).hasPrefix(advice), "\(status)")
            }
            var draft = BuiltInHookDraft(.obsidian)
            draft.folder = file("gone").path
            let reason = try await HookFailureReason.text(run(draft, "notes.finished"), of: .obsidian)
            XCTAssertEqual(reason, "the settings name a folder that is not there")
            XCTAssertTrue(try XCTUnwrap(HookFailureReason.advice(for: reason)).hasPrefix("If it is on another disk, connect the disk."))
            XCTAssertNil(HookFailureReason.advice(for: "exit code 1"))
        }
    }
#endif
