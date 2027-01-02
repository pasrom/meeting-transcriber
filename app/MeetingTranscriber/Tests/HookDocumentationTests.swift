#if !APPSTORE
    @testable import Automation
    @testable import Core
    @testable import Pipeline
    import XCTest

    /// `docs/hooks.md` against what the app does: the examples in it are run the
    /// way the app runs a hook, and it names every field that is sent.
    final class HookDocumentationTests: XCTestCase {
        private let docs = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../docs").standardizedFileURL

        private func page() throws -> String {
            try String(contentsOf: docs.appendingPathComponent("hooks.md"), encoding: .utf8)
        }

        private var samples: [URL] {
            get throws {
                try FileManager.default.contentsOfDirectory(at: docs.appendingPathComponent("hooks"), includingPropertiesForKeys: nil)
                    .filter { $0.pathExtension == "json" }
            }
        }

        // MARK: - The examples

        /// The text in the page is the file, which the next test runs.
        func testThePageShowsTheExamplesAsTheyAre() throws {
            let page = try page()
            for name in ["copy-notes.sh", "copy-notes.py", "my-own-name.sh", "people.sh"] {
                let script = try String(contentsOf: docs.appendingPathComponent("hooks/\(name)"), encoding: .utf8)
                XCTAssertTrue(page.contains("\n\(script)```"), name)
            }
        }

        /// Through the real runner, with its environment and working folder. A
        /// copy whose `Notes` folder is in the test's own folder, since `HOME`
        /// is the user's.
        func testTheExamplesCopyTheNotes() async throws {
            // `\c` ends the output of an `echo` that reads escapes.
            let title = "Plan \"B\" $(id) \\c and more\nsecond line"
            for (name, home) in [("copy-notes.sh", "\"$HOME/Notes"), ("copy-notes.py", "pathlib.Path.home()")] {
                let dir = try makeTempDirectory(prefix: "hook_docs")
                let notes = dir.appendingPathComponent("a meeting.md")
                try Data("# Notes".utf8).write(to: notes)
                let script = try String(contentsOf: docs.appendingPathComponent("hooks/\(name)"), encoding: .utf8)
                XCTAssertTrue(script.contains(home), "test premise: \(name)")
                let body = script.replacingOccurrences(
                    of: home, with: name.hasSuffix(".py") ? "pathlib.Path(\"\(dir.path)\")" : "\"\(dir.path)/Notes",
                )
                let hook = dir.appendingPathComponent(name)
                try Data(body.utf8).write(to: hook)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: hook.path)
                func start(title: MeetingTitle, isCopied: Bool = true) async throws -> HookRun {
                    let payload = HookPayload(FinishedNotes(
                        jobID: UUID(), title: title, capture: nil, notesPath: notes, transcriptPath: nil,
                        notesSource: isCopied ? notes.withoutLinks : nil,
                    ))
                    return try await HookRunner(temporaryFolder: dir).run(hook.path, input: payload.line(), copies: payload.copies)
                }

                let run = try await start(title: MeetingTitle(text: title, origin: .meeting))

                XCTAssertEqual(run.outcome, .succeeded, "\(name): \(run.errorOutput)")
                XCTAssertTrue(run.errorOutput.contains(title), run.errorOutput)
                let copy = dir.appendingPathComponent("Notes/a meeting.md")
                XCTAssertEqual(try String(contentsOf: copy, encoding: .utf8), "# Notes", name)

                // Again, over the file of the first run.
                try Data("# New notes".utf8).write(to: notes)
                let unnamed = try await start(title: MeetingTitle(text: "Teams Call", origin: .placeholder))
                XCTAssertEqual(try String(contentsOf: copy, encoding: .utf8), "# New notes", name)
                XCTAssertEqual(unnamed.outcome, .succeeded, "\(name): \(unnamed.errorOutput)")
                XCTAssertTrue(unnamed.errorOutput.contains("the notes of an untitled meeting"), unnamed.errorOutput)

                let uncopied = try await start(title: MeetingTitle(text: title, origin: .meeting), isCopied: false)
                XCTAssertEqual(uncopied.outcome, .exited(1), name)
                XCTAssertEqual(uncopied.errorOutput.split(separator: "\n").last, "the app made no copy of the notes", name)

                let recording = try Data(contentsOf: docs.appendingPathComponent("hooks/recording.finished.json"))
                let other = await HookRunner(temporaryFolder: dir).run(hook.path, input: recording)
                XCTAssertEqual(other.outcome, .succeeded, "\(name): \(other.errorOutput)")
            }
        }

        /// Asked the sample question, and one where the microphone heard two.
        func testTheExampleThatAnswersIsUnderstood() async throws {
            let dir = try makeTempDirectory(prefix: "hook_docs")
            let hook = try copyOfMyOwnName(in: dir)
            for (voices, expected) in [(["R_S1", "M_S1"], ["M_S1": "Speaker A"]), (["M_S1", "M_S2"], [:]), (["R_S1"], [:])] {
                let question = try HookNamesQuestion(.sample(voices: voices))

                let run = try await HookRunner(temporaryFolder: dir).ask(hook.path, input: question.line())

                XCTAssertEqual(run.outcome, .succeeded, run.errorOutput)
                XCTAssertEqual(try HookNamesAnswer.suggested(in: run.output, to: question).names, expected, "\(voices)")
            }
        }

        /// An example with something of this Mac replaced by something of the test.
        private func copy(of name: String, in dir: URL, replacing own: String, with replacement: String) throws -> URL {
            let original = docs.appendingPathComponent("hooks/\(name)")
            XCTAssertTrue(FileManager.default.isExecutableFile(atPath: original.path), "test premise: \(name)")
            let script = try String(contentsOf: original, encoding: .utf8)
            XCTAssertTrue(script.contains(own), "test premise: \(name)")
            let hook = dir.appendingPathComponent(name)
            try Data(script.replacingOccurrences(of: own, with: replacement).utf8).write(to: hook)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: hook.path)
            return hook
        }

        /// Without the name of whoever runs the test.
        private func copyOfMyOwnName(in dir: URL) throws -> URL {
            try copy(of: "my-own-name.sh", in: dir, replacing: "$(id -F)", with: "Speaker A")
        }

        /// With the list in the test's own folder.
        private func copyOfPeople(in dir: URL) throws -> URL {
            try copy(of: "people.sh", in: dir, replacing: "$HOME/", with: "\(dir.path)/")
        }

        /// As somebody tries them, with a sample piped in: in a folder with files of
        /// their own, which may have any name.
        func testTheExamplesLeaveTheFolderTheyAreTriedInAlone() throws {
            let dir = try makeTempDirectory(prefix: "hook_docs")
            let folder = dir.appendingPathComponent("mine")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let files = ["answer.plist", "request.json"].map { folder.appendingPathComponent($0) }
            for file in files {
                try Data("mine".utf8).write(to: file)
            }
            try Data("Alex".utf8).write(to: dir.appendingPathComponent("meeting-people.txt"))
            for hook in try [copyOfMyOwnName(in: dir), copyOfPeople(in: dir)] {
                for (sample, answers) in [("names.requested", true), ("notes.finished", false)] {
                    let (program, output) = (Process(), Pipe())
                    program.executableURL = hook
                    program.currentDirectoryURL = folder
                    program.standardInput = try FileHandle(forReadingFrom: docs.appendingPathComponent("hooks/\(sample).json"))
                    program.standardOutput = output
                    try program.run()
                    let answer = output.fileHandleForReading.readDataToEndOfFile()
                    program.waitUntilExit()

                    let name = "\(hook.lastPathComponent) \(sample)"
                    XCTAssertEqual(program.terminationStatus, 0, name)
                    XCTAssertEqual(!answer.isEmpty, answers, name)
                    XCTAssertEqual(
                        try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(), files.map(\.lastPathComponent), name,
                    )
                    XCTAssertEqual(try files.map { try String(contentsOf: $0, encoding: .utf8) }, ["mine", "mine"], name)
                }
            }
        }

        func testTheExampleThatListsPeopleIsUnderstood() async throws {
            let dir = try makeTempDirectory(prefix: "hook_docs")
            let hook = try copyOfPeople(in: dir)
            let question = try HookNamesQuestion(.sample())
            let unlisted = try await HookRunner(temporaryFolder: dir).ask(hook.path, input: question.line())
            XCTAssertEqual(unlisted.outcome, .succeeded, "without a list there is nothing to say: \(unlisted.errorOutput)")
            XCTAssertEqual(unlisted.output, Data())
            try Data("Alex\n\nJan \"K\" Kowalski\n-x\nKim".utf8).write(to: dir.appendingPathComponent("meeting-people.txt"))

            let run = try await HookRunner(temporaryFolder: dir).ask(hook.path, input: question.line())

            XCTAssertEqual(run.outcome, .succeeded, run.errorOutput)
            XCTAssertEqual(
                try HookNamesAnswer.suggested(in: run.output, to: question), .init(participants: ["Alex", "Jan \"K\" Kowalski", "-x", "Kim"]),
            )
        }

        func testTheAnswerInThePageIsUnderstood() throws {
            let question = try HookNamesQuestion(.sample(), eventID: "0F0E3B52-5C0B-4C55-9F0C-0E7A4B7B1E11")
            let answer = try XCTUnwrap(page().components(separatedBy: "```json\n").last?.components(separatedBy: "```").first)
            XCTAssertEqual(
                try HookNamesAnswer.suggested(in: Data(answer.utf8), to: question), .init(names: ["R_S1": "Alex"], participants: ["Alex", "Kim"]),
            )
        }

        // MARK: - The fields

        /// The type in the page is the type that is sent, and "or null" stands
        /// where null is sent and nowhere else.
        func testThePageGivesEveryFieldItsTypeAndSaysWhereNullCanBe() throws {
            let rows = try documentedTypes()
            var payloads = try samples.map { try Data(contentsOf: $0) }
            XCTAssertGreaterThanOrEqual(payloads.count, 6, "test premise")
            // The nulls no sample shows: a recording without a microphone, and
            // files that are not copied.
            try payloads.append(HookPayload(FinishedRecording(
                title: MeetingTitle(text: "a", origin: .meeting), appName: "Teams",
                capture: CaptureWindow(startedAt: Date(), endedAt: Date()),
                outcome: .recordOnly(RecordOnlyOutput(
                    mix: URL(fileURLWithPath: "/mix.wav"), app: URL(fileURLWithPath: "/app.wav"), mic: nil,
                    sidecar: URL(fileURLWithPath: "/meta.json"),
                )),
            )) { _ in false }.line())
            try payloads.append(HookPayload(FinishedNotes(
                jobID: UUID(), title: MeetingTitle(text: "a", origin: .meeting), capture: nil,
                notesPath: URL(fileURLWithPath: "/a.md"), transcriptPath: nil,
            )).line())
            try payloads.append(HookNamesQuestion(.sample(voices: ["S1"], spoken: nil)).line())
            try payloads.append(HookNamesQuestion(.sample(voices: ["S1"], spoken: [nil])).line())
            var sent = Set<String>(), null = Set<String>()
            for payload in payloads {
                for (field, value) in try Self.fields(JSONSerialization.jsonObject(with: payload)) {
                    guard let row = rows[field] else {
                        // An object that only groups fields has no row.
                        XCTAssertTrue(value is [String: Any], "\(field) is sent and not in the page")
                        continue
                    }
                    sent.insert(field)
                    if value is NSNull {
                        null.insert(field)
                    } else {
                        XCTAssertTrue(Self.matches(value, row.type), "\(field) is no \(row.type): \(value)")
                    }
                }
            }
            XCTAssertEqual(sent, Set(rows.keys), "the page lists what is never sent")
            XCTAssertEqual(null, Set(rows.filter(\.value.canBeNull).keys))
        }

        /// The rows of the tables of fields.
        private func documentedTypes() throws -> [String: (type: String, canBeNull: Bool)] {
            var rows: [String: (type: String, canBeNull: Bool)] = [:]
            for line in try page().split(separator: "\n") {
                let cells = line.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }
                guard line.hasPrefix("| `"), cells.count >= 2 else { continue }
                let type = cells[1].replacingOccurrences(of: " or null", with: "")
                rows[cells[0].trimmingCharacters(in: ["`"])] = (type, type != cells[1])
            }
            return rows
        }

        private static func matches(_ value: Any, _ type: String) -> Bool {
            let text = value as? String
            return switch type {
            case "object": value is [String: Any]
            case "string": text != nil
            case "path": text?.hasPrefix("/") == true
            case "boolean": CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID()
            case "array": value is [Any]
            case "time": text?.wholeMatch(of: /\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z/) != nil
            default: false
            }
        }

        /// Every value with its dotted name, objects and arrays included.
        private static func fields(_ value: Any, _ name: String = "") -> [(String, Any)] {
            let own = name.isEmpty || name.hasSuffix("[]") ? [] : [(name, value)]
            if let array = value as? [Any] { return own + array.flatMap { fields($0, "\(name)[]") } }
            guard let object = value as? [String: Any] else { return own }
            return own + object.flatMap { fields($0.value, name.isEmpty ? $0.key : "\(name).\($0.key)") }
        }

        func testThePageNamesEveryEventAndTheVersion() throws {
            let page = try page()
            for event in HookPayload.Event.allCases {
                XCTAssertTrue(page.contains("### `\(event.rawValue)`"), event.rawValue)
            }
            XCTAssertTrue(page.contains("### `\(HookNamesQuestion.event)`"))
            XCTAssertTrue(page.contains("| `hook_api_version` | string | The version of what this page describes, `\"\(HookPayload.apiVersion)\"` |"))
        }
    }
#endif
