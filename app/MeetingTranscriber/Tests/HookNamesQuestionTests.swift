#if !APPSTORE
    @testable import Automation
    @testable import Pipeline
    import XCTest

    /// What a hook is asked about speakers, and which answers count.
    final class HookNamesQuestionTests: XCTestCase {
        private func question(_ voices: [String] = ["M_S1", "R_S1"]) throws -> HookNamesQuestion {
            try HookNamesQuestion(.sample(voices: voices), eventID: "the question")
        }

        private func answer(
            _ names: String, people: String = "[]", event: String = "the question", version: String = HookPayload.apiVersion,
        ) -> Data {
            Data(#"{"hook_api_version": "\#(version)", "event_id": "\#(event)", "participants": \#(people), "names": \#(names)}"#.utf8)
        }

        private func names(_ output: Data) throws -> [String: String] {
            try HookNamesAnswer.suggested(in: output, to: question()).names
        }

        /// What becomes of this name for `R_S1`, next to a good one.
        private func accepted(_ name: String) throws -> String? {
            let entries = try JSONSerialization.data(withJSONObject: [["label": "R_S1", "name": name], ["label": "M_S1", "name": "Speaker A"]])
            let names = try names(answer(XCTUnwrap(String(bytes: entries, encoding: .utf8))))
            XCTAssertEqual(names["M_S1"], "Speaker A", "the other name has to stay: \(name.debugDescription)")
            return names["R_S1"]
        }

        // MARK: - The question

        func testItIsSentAsTheSampleShows() throws {
            let sample = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .appendingPathComponent("../../../docs/hooks/names.requested.json").standardizedFileURL
            let occurredAt = try Date("2026-01-15T10:49:20.118Z", strategy: .iso8601.year().month().day().time(includingFractionalSeconds: true))
            let job = try XCTUnwrap(UUID(uuidString: "6F9619FF-8B86-4D01-B42D-00CF4FC964FF"))
            let question = try HookNamesQuestion(.sample(jobID: job), eventID: "0F0E3B52-5C0B-4C55-9F0C-0E7A4B7B1E11", occurredAt: occurredAt)

            XCTAssertEqual(try String(bytes: question.line(), encoding: .utf8), try String(contentsOf: sample, encoding: .utf8))
        }

        func testEveryQuestionHasAnIDOfItsOwn() throws {
            let speakers = try SpeakersToName.sample()
            XCTAssertNotEqual(HookNamesQuestion(speakers).eventID, HookNamesQuestion(speakers).eventID)
        }

        // MARK: - The answer as a whole

        func testNothingAndWhiteSpaceAreAnAnswer() throws {
            for output in ["", " \n\t ", String(bytes: answer("[]"), encoding: .utf8) ?? "?"] {
                XCTAssertEqual(try names(Data(output.utf8)), [:], output)
            }
        }

        func testUnknownFieldsAreIgnored() throws {
            XCTAssertEqual(try names(answer(#"[{"label": "R_S1", "name": "Alex", "confidence": 0.3}], "more": [1]"#)), ["R_S1": "Alex"])
        }

        func testAnAnswerThatIsNotTheObjectFails() throws {
            let entry = #"{"label": "R_S1", "name": "Alex"}"#
            let broken = [
                "Alex", "[]", "{}", #"{"event_id": "the question", "names": []}"#,
                #"{"hook_api_version": "0.1.2", "names": []}"#,
            ].map { Data($0.utf8) } + [
                answer("null"), answer(#"{"R_S1": "Alex"}"#), answer(#"[\#(entry), "Alex"]"#), answer(#"[\#(entry), {"label": "M_S1"}]"#),
                answer(#"[\#(entry), {"label": "M_S1", "name": null}]"#), answer(#"[\#(entry), {"label": 1, "name": "Alex"}]"#),
                Data([0xFF, 0xFE]) + answer("[]"),
            ]
            for output in broken {
                XCTAssertThrowsError(try names(output), String(bytes: output, encoding: .utf8) ?? "no text") { error in
                    XCTAssertEqual(error as? HookNamesAnswer.Problem, .notReadable)
                }
            }
        }

        func testAnAnswerToAnotherQuestionFails() {
            XCTAssertThrowsError(try names(answer("[]", event: "another"))) { error in
                XCTAssertEqual(error as? HookNamesAnswer.Problem, .otherQuestion)
            }
        }

        func testOnlyTheFirstTwoNumbersOfTheVersionCount() throws {
            XCTAssertEqual(try names(answer(#"[{"label": "R_S1", "name": "Alex"}]"#, version: "0.1.99")), ["R_S1": "Alex"])
            for version in ["0.2.0", "1.1.2", "0", "", "0.10.2", "0.1", "0.1.", "0.1.x", "0.1.2.3", " 0.1.2", "0.1.2-beta"] {
                XCTAssertThrowsError(try names(answer("[]", version: version)), version) { error in
                    XCTAssertEqual(error as? HookNamesAnswer.Problem, .otherVersion)
                }
            }
        }

        // MARK: - The people

        private func people(_ list: String) throws -> [String] {
            try HookNamesAnswer.suggested(in: answer("[]", people: list), to: question()).participants
        }

        /// A program that knows who was there, and not who spoke.
        func testPeopleCanBeListedWithoutNames() throws {
            let listed = Data(#"{"hook_api_version": "0.1.2", "event_id": "the question", "participants": ["Alex", " Kim "]}"#.utf8)
            XCTAssertEqual(try HookNamesAnswer.suggested(in: listed, to: question()), .init(participants: ["Alex", "Kim"]))
            let neither = Data(#"{"hook_api_version": "0.1.2", "event_id": "the question"}"#.utf8)
            XCTAssertEqual(try HookNamesAnswer.suggested(in: neither, to: question()), .init())
        }

        func testAListOfSomethingElseFails() {
            for list in ["null", #""Alex""#, #"["Alex", 1]"#, #"["Alex", null]"#, #"[{"name": "Alex"}]"#] {
                XCTAssertThrowsError(try people(list), list) { error in
                    XCTAssertEqual(error as? HookNamesAnswer.Problem, .notReadable)
                }
            }
        }

        func testOnlyUsablePeopleCountAndEachOnce() throws {
            XCTAssertEqual(try people(#"["Alex", "Kim [External]", "", "R_S1", "ALEX", "Jo"]"#), ["Alex", "Jo"])
            let many = (1 ... 120).map { "Person \($0)" }
            let list = try XCTUnwrap(String(bytes: JSONEncoder().encode(["a: b"] + many), encoding: .utf8))
            XCTAssertEqual(try people(list), Array(many.prefix(100)))
        }

        // MARK: - The names

        func testGoodNamesAreTaken() throws {
            // The family is held together by joiners.
            for name in [
                "Alex",
                "Jan Kowalski",
                "Anne-Marie O'Neill (guest)",
                "\u{674E}\u{5C0F}\u{9F99}",
                "A \u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}",
                "3",
            ] {
                XCTAssertEqual(try accepted(name), name)
            }
            XCTAssertEqual(try accepted(" Alex\n"), "Alex")
        }

        func testANameThatWouldBreakATranscriptIsLeftOut() throws {
            let names = [
                "", "  ", "Alex [External]", "Alex: I agree", "<b>Alex", "`Alex`", "A\nB", "A\tB", "A\u{85}B", "A\u{2028}B", "A\u{2029}B",
                "A\u{A0}B", "A\u{3000}B", "A\u{200B}B", "A\u{202E}B", "A\u{E000}B", "A\u{0378}B", "A\u{0}B", "\u{200D}", "...", "M_S1", "R_S1",
            ]
            for name in names {
                XCTAssertNil(try accepted(name), name.debugDescription)
            }
        }

        func testALongNameIsLeftOut() throws {
            XCTAssertNotNil(try accepted(String(repeating: "a", count: 100)))
            XCTAssertNil(try accepted(String(repeating: "a", count: 101)))
            // One character each, of 11 bytes.
            XCTAssertNil(try accepted("a" + String(repeating: "\u{1F468}\u{200D}\u{1F469}", count: 50)))
        }

        func testALabelThatIsUnknownOrThereTwiceIsLeftOut() throws {
            let entries = #"""
            [{"label": "R_S9", "name": "Kim"}, {"label": "M_S1", "name": "Sam"}, {"label": "R_S1", "name": "Alex"},
             {"label": "M_S1", "name": "Sam"}]
            """#
            XCTAssertEqual(try names(answer(entries)), ["R_S1": "Alex"])
        }

        func testTwoVoicesCanHaveOneName() throws {
            let entries = #"[{"label": "M_S1", "name": "Alex"}, {"label": "R_S1", "name": "Alex"}]"#
            XCTAssertEqual(try names(answer(entries)), ["M_S1": "Alex", "R_S1": "Alex"])
        }
    }
#endif
