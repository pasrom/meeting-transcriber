#if !APPSTORE
    @testable import Automation
    @testable import Core
    @testable import MeetingTranscriber
    @testable import Pipeline
    @testable import SpeechProcessing
    import SwiftUI
    import ViewInspector
    import XCTest

    /// The Hooks section in Settings → Integrations: one test per control, and that a
    /// program is only added after the user was asked.
    @MainActor
    final class HooksSettingsSectionTests: XCTestCase {
        private let programs = FakeHookPrograms()
        private let event = HookPayload.Event.notesFinished.rawValue
        // swiftlint:disable implicitly_unwrapped_optional
        private var settings: AppSettings!
        private var dispatcher: HookDispatcher!
        // swiftlint:enable implicitly_unwrapped_optional

        override func setUp() async throws {
            try await super.setUp()
            settings = try makeIsolatedSettings()
            dispatcher = HookDispatcher(
                hooks: { [settings] in settings?.hooks ?? [] }, notifier: SilentNotifier(), run: programs.run,
            )
        }

        override func tearDown() async throws {
            dispatcher = nil
            settings = nil
            try await super.tearDown()
        }

        private func makeModel(picking path: String? = nil) -> HooksSettingsModel {
            HooksSettingsModel(settings: settings, dispatcher: dispatcher, questions: .idle) { path.map { URL(fileURLWithPath: $0) } }
        }

        private func control(_ identifier: String, _ model: HooksSettingsModel? = nil) throws -> InspectableView<ViewType.ClassifiedView> {
            try HooksSettingsSection(model: model ?? makeModel()).inspect().find(viewWithAccessibilityIdentifier: identifier)
        }

        @discardableResult
        private func addHook(_ path: String = "/hooks/archive") throws -> HookConfiguration.ID {
            settings.addHook(at: path)
            let id = try XCTUnwrap(settings.hooks.last?.id)
            settings.setHook(id, gets: event, true)
            return id
        }

        private func send() {
            dispatcher.send(HookPayload(FinishedNotes(
                jobID: UUID(), title: MeetingTitle(text: "a", origin: .meeting), capture: nil,
                notesPath: URL(fileURLWithPath: "/notes/a.md"), transcriptPath: nil,
            )))
        }

        /// A hook with one failed run that wrote `output`.
        private func addFailedHook(output: String = "") async throws -> HookConfiguration.ID {
            let id = try addHook()
            send()
            await programs.waitForStarts(1)
            programs.endNext(.exited(3), errorOutput: output)
            await waitFor { [dispatcher] in dispatcher?.counts.failed == 1 }
            return id
        }

        // MARK: - Adding

        func testAProgramIsAddedOnlyAfterTheUserAgreed() async throws {
            let path = try makeExecutableScript(in: makeTempDirectory(prefix: "hook_add"), name: "archive", body: "true")
            let model = makeModel(picking: path)

            try control(A11yID.hookAddOwnItem, model).button().tap()
            await waitFor { model.candidate != nil }

            XCTAssertEqual(settings.hooks, [], "added before the user was asked")
            let alert = try HooksSettingsSection(model: model).inspect().find(ViewType.Alert.self)
            XCTAssertTrue(try alert.title().string().contains("archive"))
            XCTAssertEqual(try alert.message().text().string(), HookConsentText.message(path: path))
            try alert.actions().find(button: "Add Hook").tap()

            XCTAssertEqual(settings.hooks.map(\.path), [path])
            XCTAssertEqual(settings.hooks.first?.events, [], "every event is a choice of its own")
        }

        /// SwiftUI reports an identifier of a section on every control in it,
        /// instead of the control's own.
        func testTheSectionDoesNotHideTheIdentifiersOfItsControls() throws {
            XCTAssertNoThrow(try control(A11yID.hookAddButton).menu())
            let section = try HooksSettingsSection(model: makeModel()).inspect().find(ViewType.Section.self)
            XCTAssertThrowsError(try section.accessibilityIdentifier())
        }

        func testCancellingAddsNothing() async throws {
            let path = try makeExecutableScript(in: makeTempDirectory(prefix: "hook_add"), name: "archive", body: "true")
            let model = makeModel(picking: path)
            await model.pick()?.value

            try HooksSettingsSection(model: model).inspect().find(ViewType.Alert.self).actions().find(button: "Cancel").tap()

            XCTAssertEqual(settings.hooks, [])
        }

        func testClosingThePanelAsksNothing() async {
            let model = makeModel()
            await model.pick()?.value
            XCTAssertNil(model.candidate)
            XCTAssertNil(model.refusal)
        }

        /// The panel is one at a time, whoever presses again.
        func testASecondPressWhileThePanelIsOpenDoesNothing() async {
            let model = makeModel()
            let first = model.pick()
            XCTAssertNil(model.pick())
            await first?.value
            XCTAssertFalse(model.isPicking)
        }

        func testAFileThatWouldNotBeStartedIsNotOffered() async throws {
            let file = try makeTempDirectory(prefix: "hook_add").appendingPathComponent("notes.txt")
            try Data().write(to: file)
            let model = makeModel(picking: file.path)

            await model.pick()?.value

            XCTAssertNil(model.candidate)
            XCTAssertEqual(model.refusal, .init(name: "notes.txt", reason: "It would not be started: the file is not executable."))
        }

        func testAProgramOnTheListIsNotOfferedAgain() async throws {
            let path = try makeExecutableScript(in: makeTempDirectory(prefix: "hook_add"), name: "archive", body: "true")
            settings.addHook(at: path)
            let model = makeModel(picking: path)

            await model.pick()?.value

            XCTAssertNil(model.candidate)
            XCTAssertEqual(model.refusal, .init(name: "archive", reason: "It is on the list already."))
        }

        /// A link has to come back as the link.
        func testThePanelPicksOneFileAndKeepsALink() {
            final class Panel: HookPanelSettings {
                var canChooseFiles = false
                var canChooseDirectories = true
                var canCreateDirectories = false
                var allowsMultipleSelection = true
                var resolvesAliases = true
            }
            let panel = Panel()
            HookFilePanel.configure(panel)
            XCTAssertTrue(panel.canChooseFiles)
            XCTAssertFalse(panel.canChooseDirectories)
            XCTAssertFalse(panel.allowsMultipleSelection)
            XCTAssertFalse(panel.resolvesAliases)
            HookFilePanel.configureForFolder(panel)
            XCTAssertFalse(panel.canChooseFiles)
            XCTAssertTrue(panel.canChooseDirectories)
            XCTAssertTrue(panel.canCreateDirectories)
            XCTAssertFalse(panel.allowsMultipleSelection)
        }

        // MARK: - One hook

        func testTheSwitchTurnsTheHookOff() throws {
            try addHook()
            try control(A11yID.hookToggle(0)).toggle().tap()
            XCTAssertEqual(settings.hooks.first?.isEnabled, false)
        }

        func testAnEventIsTurnedOnForThatHookOnly() throws {
            settings.addHook(at: "/hooks/a")
            settings.addHook(at: "/hooks/b")
            for kind in HookPayload.Event.allCases {
                try control(A11yID.hookEventToggle(1, kind.rawValue)).toggle().tap()
                XCTAssertEqual(settings.hooks.map(\.events), [[], [kind.rawValue]])
                settings.setHook(settings.hooks[1].id, gets: kind.rawValue, false)
            }
        }

        func testRemoveTakesTheHookOffTheList() throws {
            try addHook("/hooks/a")
            try addHook("/hooks/b")
            try control(A11yID.hookRemoveButton(0)).button().tap()
            XCTAssertEqual(settings.hooks.map(\.path), ["/hooks/b"])
        }

        func testRunAgainStartsTheFailedRun() async throws {
            _ = try await addFailedHook()
            try control(A11yID.hookRunAgainButton(0)).button().tap()
            await programs.waitForStarts(2)
            XCTAssertEqual(dispatcher.counts.failed, 0)
        }

        func testRunAgainIsOffWhileTheHookMayNotHaveTheEvent() async throws {
            let id = try await addFailedHook()
            settings.setHook(id, enabled: false)
            XCTAssertTrue(try control(A11yID.hookRunAgainButton(0)).button().isDisabled())
        }

        func testClearForgetsTheFailures() async throws {
            _ = try await addFailedHook()
            try control(A11yID.hookClearButton(0)).button().tap()
            XCTAssertEqual(dispatcher.counts.failed, 0)
            XCTAssertThrowsError(try control(A11yID.hookClearButton(0)), "nothing is left to clear")
        }

        func testShowDetailsOpensTheFailuresOfThatHook() async throws {
            let id = try await addFailedHook()
            let model = makeModel()
            try control(A11yID.hookDetailsButton(0), model).button().tap()
            XCTAssertEqual(model.details?.id, id)
        }

        // MARK: - Words

        func testTheStatusLineIsShown() async throws {
            _ = try await addFailedHook()
            let line = try control(A11yID.hookStatus(0)).text().string()
            XCTAssertTrue(line.hasPrefix("1 failed, last: exit code 3, "), line)
        }

        func testTheQuestionOfRunAgainSpeaksOfOneEventOrOfMore() {
            XCTAssertEqual(
                HookStatusText.olderExplained(1),
                "It failed before you changed this hook. Now it would go where the hook sends or writes today, with what is turned on today.",
            )
            XCTAssertEqual(
                HookStatusText.olderExplained(2),
                "They failed before you changed this hook. Now they would go where the hook sends or writes today, with what is turned on today.",
            )
        }

        func testTheStatusLine() {
            let hook = HookConfiguration(path: "/hooks/a", isEnabled: true, events: [event])
            let failure = HookDispatcher.Failure(
                event: .init(name: event, input: Data(), copies: [], job: "-", program: .file("/hooks/a")), endedAt: Date(), run: HookRun(outcome: .exited(1)),
            )
            func line(_ hook: HookConfiguration, _ status: HookDispatcher.Status) -> String? {
                HookStatusText.line(hook, status) { _ in "10:52" }
            }
            XCTAssertNil(line(hook, .init()))
            XCTAssertEqual(
                line(hook, .init(isRunning: true, waiting: 2, failures: [failure, failure], notDelivered: 4)),
                "Running. 2 waiting. 2 failed, last: exit code 1, 10:52. 4 not delivered, too many were waiting.",
            )
            var idle = hook
            idle.events = []
            XCTAssertEqual(line(idle, .init()), "Not started for anything yet: turn on an event.")
            idle.isEnabled = false
            XCTAssertNil(line(idle, .init()))
        }

        // MARK: - Speaker names

        func testTheBoxForNamesAsksBeforeItIsSet() throws {
            let id = try addHook()
            let model = makeModel()
            func box() throws -> InspectableView<ViewType.Toggle> {
                try control(A11yID.hookNamesToggle(0), model).toggle()
            }
            func alert() throws -> InspectableView<ViewType.Alert> {
                try HooksSettingsSection(model: model).inspect().find(ViewType.Alert.self) { alert in
                    try alert.title().string() == HookConsentText.namesTitle("archive")
                }
            }

            try box().tap()
            XCTAssertFalse(settings.hooks[0].suggestsNames, "set before the user was asked")
            XCTAssertEqual(try alert().message().text().string(), HookConsentText.names)
            try alert().actions().find(button: "Cancel").tap()
            model.namesCandidate = nil
            XCTAssertFalse(settings.hooks[0].suggestsNames)
            XCTAssertFalse(try box().isOn())

            try box().tap()
            try alert().actions().find(button: "Allow").tap()
            model.namesCandidate = nil
            XCTAssertEqual(settings.hooks.suggestingNames?.id, id)

            try box().tap()
            XCTAssertFalse(settings.hooks[0].suggestsNames, "clearing it needs no question")
        }

        func testAnotherHookThatSuggestsNamesLocksTheBox() throws {
            let first = try addHook("/hooks/teams-names")
            let second = try addHook("/hooks/other")
            settings.setHook(first, suggestsNames: true)
            func isLocked(_ index: Int) throws -> Bool {
                try control(A11yID.hookNamesToggle(index)).toggle().isDisabled()
            }
            XCTAssertFalse(try isLocked(0))
            XCTAssertTrue(try isLocked(1))
            XCTAssertEqual(try control(A11yID.hookNamesStatus(1)).text().string(), "teams-names already suggests names.")

            settings.setHook(first, enabled: false)
            XCTAssertFalse(try isLocked(0), "its own can always be cleared")
            XCTAssertFalse(try isLocked(1))
            settings.setHook(second, suggestsNames: true)
            settings.setHook(first, enabled: true)
            XCTAssertFalse(try control(A11yID.hookNamesToggle(0)).toggle().isOn(), "its consent is gone, and the box shows that")
            XCTAssertTrue(try isLocked(0))
            XCTAssertEqual(try control(A11yID.hookNamesStatus(0)).text().string(), "other already suggests names.")

            settings.hooks[0].suggestsNames = true
            XCTAssertFalse(try isLocked(1), "a list that was stored with two")
            XCTAssertEqual(
                try control(A11yID.hookNamesStatus(1)).text().string(), "Not asked for names: teams-names already suggests them.",
            )
        }

        func testAQuestionThatFailedIsShownAndCleared() async throws {
            let id = try addHook()
            settings.setHook(id, suggestsNames: true)
            let questions = HookNameQuestions(
                hooks: { [settings] in settings?.hooks ?? [] }, speakers: { try? .sample(jobID: $0) }, suggest: { _, _ in },
                run: { _, _ in HookRun(outcome: .answerTimedOut, errorOutput: "waited") },
            )
            let model = HooksSettingsModel(settings: settings, dispatcher: dispatcher, questions: questions) { nil }
            questions.ask(UUID())
            await waitFor(!questions.isAsking)

            let line = try control(A11yID.hookNamesStatus(0), model).text().string()
            XCTAssertTrue(line.hasPrefix("Speaker names failed: no answer after 60 seconds, "), line)
            XCTAssertNoThrow(try control(A11yID.hookDetailsButton(0), model))
            XCTAssertThrowsError(try control(A11yID.hookRunAgainButton(0), model), "the next meeting asks anew")
            let details = HookFailuresView(name: "a", failures: [], question: questions.lastFailure(of: id)) {}
            XCTAssertNoThrow(try details.inspect().find(text: "waited"))

            try control(A11yID.hookClearButton(0), model).button().tap()
            XCTAssertNil(questions.lastFailure(of: id))
        }

        /// What a program wrote, and what a file is called, is text of others:
        /// a link or emphasis in it stays the characters it is made of.
        func testTheTextOfOthersIsNotReadAsMarkdown() async throws {
            let output = "**done** [notes](https://example.com)"
            let id = try await addFailedHook(output: output)
            let failures = dispatcher.status(of: id).failures
            let view = HookFailuresView(name: "*a*", failures: failures) {}
            for text in ["*a*", output] {
                XCTAssertNoThrow(try view.inspect().find(text: text))
            }
            // How SwiftUI holds the text is what decides, and only a dump shows it.
            var entry = "", heading = ""
            let failure = try XCTUnwrap(failures.first)
            dump(HookFailureEntry(title: failure.eventName, endedAt: failure.endedAt, run: failure.run).body, to: &entry)
            dump(view.body, to: &heading)
            XCTAssertTrue(entry.contains("verbatim: \"\(output)\""), entry)
            XCTAssertTrue(heading.contains("verbatim: \"*a*\""), heading)
        }

        /// `/ui/tree` and `/screenshot` may show the Settings window, not the
        /// path of a program or what one wrote.
        func testTheWindowShowsNeitherAPathNorWhatAProgramWrote() async throws {
            _ = try await addFailedHook(output: "a secret")
            // Without the tooltips, which are windows of their own and `AXHelp` in
            // the accessibility tree, an attribute `/ui/tree` does not read.
            let texts = try HooksSettingsSection(model: makeModel()).inspect().findAll(ViewType.Text.self)
                .filter { !$0.pathToRoot.contains("help()") }.map { try $0.string() }
            XCTAssertTrue(texts.contains("archive"), "test premise: \(texts)")
            XCTAssertEqual(texts.filter { $0.contains("/hooks/") || $0.contains("a secret") }, [])
        }

        /// The name of the program, and not where it is.
        func testTheControlsSayWhichProgramTheyAreFor() async throws {
            _ = try await addFailedHook(output: "")
            let section = try HooksSettingsSection(model: makeModel()).inspect()
            for (identifier, name) in [
                (A11yID.hookRunAgainButton(0), "Run Again, archive"), (A11yID.hookDetailsButton(0), "Show Details, archive"),
                (A11yID.hookClearButton(0), "Clear, archive"), (A11yID.hookRemoveButton(0), "Remove, archive"), (A11yID.hookToggle(0), "archive"),
            ] {
                XCTAssertEqual(try section.find(viewWithAccessibilityIdentifier: identifier).accessibilityLabel().string(), name)
            }
        }

        /// The path has to be readable in full before the user agrees.
        func testTheConfirmationNamesTheFileAndWhatItMayDo() {
            let message = HookConsentText.message(path: "/Users/me/bin/archive")
            XCTAssertTrue(message.hasPrefix("/Users/me/bin/archive\n"))
            XCTAssertTrue(message.contains("with the rights of your user account"))
            XCTAssertTrue(message.contains("does not get the permissions you gave Meeting Transcriber"))
            XCTAssertTrue(message.contains("macOS may ask you separately, or refuse"))
            XCTAssertTrue(message.contains("files: the transcript, with what was said and the names of the speakers the app knows;"))
            XCTAssertTrue(message.contains("; the meeting notes and the transcript; or the recording and the file"))
            XCTAssertTrue(message.contains("the file with its details, which includes the participants"))
            XCTAssertTrue(message.contains("can send all of that anywhere"))
            XCTAssertTrue(message.contains("not who may change the folder"))
        }

        // MARK: - Around it

        func testTheLinkLeadsToTheDocumentOfThisRepository() throws {
            let url = try control(A11yID.hookDocumentationLink).link().url()
            let path = try XCTUnwrap(url.absoluteString.components(separatedBy: "/blob/main/").last)
            let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../..")
            XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(path).standardizedFileURL.path), path)
        }

        func testIntegrationsShowsTheSectionItIsGiven() throws {
            let settings = try XCTUnwrap(settings)
            func hasSection(_ model: HooksSettingsModel?) throws -> Bool {
                let view = SettingsView(
                    settings: settings, navigator: SettingsNavigator(), whisperKitEngine: WhisperKitEngine(), parakeetEngine: ParakeetEngine(),
                    cohereEngine: CohereEngine(), recognitionStatsLog: RecognitionStatsLog(), stageTimingLog: StageTimingLog(),
                    recordingsDeleted: { _ in nil },
                    recordingsDeletedByFolder: { _ in nil },
                ).hooks(model)
                return try !view.detailView(for: .integrations).inspect()
                    .findAll { try $0.accessibilityIdentifier() == A11yID.hookAddButton }.isEmpty
            }
            XCTAssertTrue(try hasSection(makeModel()))
            XCTAssertFalse(try hasSection(nil))
        }

        /// The Notion setting says that the file stays, and only when it does.
        func testTheNotionSettingSaysThatTheFileStays() throws {
            settings.notionExportEnabled = true
            func note() -> Bool {
                (try? NotionExportSettingsView(settings: settings).inspect()
                    .find(viewWithAccessibilityIdentifier: A11yID.hookNotionNote)) != nil
            }
            settings.addHook(at: "/hooks/a")
            XCTAssertFalse(note(), "a hook that gets no notes keeps no file")
            try settings.setHook(XCTUnwrap(settings.hooks.first?.id), gets: event, true)
            XCTAssertTrue(note())
        }

        /// A ready-made hook is told about it like any other.
        func testTheNotionSettingKnowsTheReadyMadeHooks() async throws {
            settings.notionExportEnabled = true
            func note() -> Bool {
                (try? NotionExportSettingsView(settings: settings).inspect()
                    .find(viewWithAccessibilityIdentifier: A11yID.hookNotionNote)) != nil
            }
            XCTAssertFalse(note())
            let id = try await settings.addBuiltInHook(.obsidian(folder: "/a"), events: [event])
            XCTAssertTrue(note())
            settings.setBuiltInHook(id, enabled: false)
            XCTAssertFalse(note())
        }

        /// A leaked token must not become a program that runs: the debug routes
        /// may operate none of these controls.
        func testNoDebugRouteMayOperateAHookControl() async throws {
            _ = try await addFailedHook()
            let identifiers = try HooksSettingsSection(model: makeModel()).inspect()
                .findAll { (try? $0.accessibilityIdentifier()) != nil }
                .map { try $0.accessibilityIdentifier() }
            XCTAssertGreaterThanOrEqual(Set(identifiers).count, 8, "test premise: every control is there")
            for identifier in identifiers {
                XCTAssertTrue(identifier.hasPrefix("hook"), identifier)
            }
            let operable = DebugRPCServer.uiPressAllowedIdentifiers.union(DebugRPCServer.uiTypeAllowedIdentifiers)
            XCTAssertEqual(operable.filter { $0.hasPrefix("hook") }, [])
        }
    }
#endif
