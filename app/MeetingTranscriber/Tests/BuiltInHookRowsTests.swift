#if !APPSTORE
    @testable import Automation
    @testable import Core
    @testable import MeetingTranscriber
    @testable import Pipeline
    @testable import SpeechProcessing
    import SwiftUI
    import ViewInspector
    import XCTest

    /// The ready-made hooks in the list of Settings → Integrations, one test per
    /// control.
    @MainActor
    final class BuiltInHookRowsTests: XCTestCase {
        private let store = BuiltInHookStore()
        private let programs = FakeHookPrograms()
        // swiftlint:disable implicitly_unwrapped_optional
        private var settings: AppSettings!
        private var dispatcher: HookDispatcher!
        private var model: HooksSettingsModel!
        // swiftlint:enable implicitly_unwrapped_optional

        private var hook: BuiltInHook? {
            settings.builtInHooks.hooks.first
        }

        override func setUp() async throws {
            try await super.setUp()
            settings = store.reload()
            dispatcher = HookDispatcher(
                hooks: { [settings] in settings?.hookSubscribers ?? [] }, notifier: SilentNotifier(), run: programs.run,
            )
            model = HooksSettingsModel(
                settings: settings, dispatcher: dispatcher, questions: .idle, formActions: StandInHookActions().actions,
            ) { nil }
        }

        override func tearDown() async throws {
            store.keychain.answerEverything()
            (model, dispatcher, settings) = (nil, nil, nil)
            try await super.tearDown()
        }

        private func section() -> HooksSettingsSection {
            HooksSettingsSection(model: model)
        }

        private func control(_ control: A11yID.HookControl, _ index: Int = 0) throws -> InspectableView<ViewType.ClassifiedView> {
            try section().inspect().find(viewWithAccessibilityIdentifier: A11yID.hookBuiltIn(index, control))
        }

        private func shows(_ identifier: A11yID.HookControl, _ index: Int = 0) -> Bool {
            (try? control(identifier, index)) != nil
        }

        private func send() {
            dispatcher.send(HookPayload(FinishedNotes(
                jobID: UUID(), title: MeetingTitle(text: "a", origin: .meeting), capture: nil,
                notesPath: URL(fileURLWithPath: "/notes/a.md"), transcriptPath: nil,
            )))
        }

        /// - Parameter count: how many have been started then.
        private func fail(_ output: String, count: Int = 1, failed: Int? = nil) async {
            send()
            await programs.waitForStarts(count)
            programs.endNext(.exited(1), errorOutput: output)
            await waitFor { [dispatcher] in dispatcher?.counts.failed == failed ?? count }
        }

        // MARK: - The menu

        func testTheMenuOpensTheFormOfEveryKind() throws {
            for kind in BuiltInHookKind.allCases {
                try section().inspect().find(viewWithAccessibilityIdentifier: A11yID.hookAddItem(kind.rawValue)).button().tap()
                XCTAssertEqual(model.form?.draft.kind, kind)
                XCTAssertNil(model.form?.hook)
            }
        }

        /// The sheet is what the model has open, with its own buttons wired to it.
        func testTheSheetIsTheOpenForm() async throws {
            model.add(.obsidian)
            model.form?.draft.folder = "/a"
            func sheet() throws -> InspectableView<ViewType.View<BuiltInHookFormView>> {
                try section().inspect().find(BuiltInHookFormView.self)
            }
            try sheet().find(viewWithAccessibilityIdentifier: A11yID.hookFormSaveButton).button().tap()
            await waitFor { [model] in model?.form == nil }
            XCTAssertEqual(hook?.settings, .obsidian(folder: "/a"))
            model.add(.webhook)
            try sheet().find(viewWithAccessibilityIdentifier: A11yID.hookFormCancelButton).button().tap()
            XCTAssertNil(model.form)
        }

        // MARK: - The row

        /// The address is not in the hook at all (see `BuiltInHookStateTests`), but
        /// the whole path is.
        func testTheRowsDoNotNameThePath() async throws {
            try await settings.addBuiltInHook(.obsidian(folder: "/Users/me/Vault/Meetings"), events: ["notes.finished"])
            await fail("")
            let section = try section().inspect()
            let texts = section.findAll(ViewType.Text.self).compactMap { try? $0.string() }
            let help = section.findAll { (try? $0.help()) != nil }.compactMap { try? $0.help().string() }
            let labels = section.findAll { (try? $0.accessibilityLabel()) != nil }.compactMap { try? $0.accessibilityLabel().string() }
            XCTAssertTrue(texts.contains { $0.contains("\u{201C}Meetings\u{201D}") }, "test premise")
            XCTAssertTrue(labels.contains { $0.contains("Meetings") }, "test premise")
            for text in texts + help + labels {
                XCTAssertFalse(text.contains("/Users/me") || text.contains("Vault/"), text)
            }
        }

        /// Else VoiceOver reads "Edit" for every row, with no word on which hook.
        func testTheControlsSayWhichHookTheyAreFor() async throws {
            try await settings.addBuiltInHook(.obsidian(folder: "/Users/me/Vault/Meetings"), events: ["notes.finished"])
            await fail("")
            func label(_ which: A11yID.HookControl) throws -> String {
                try control(which).accessibilityLabel().string()
            }
            for (which, name) in [
                (A11yID.HookControl.edit, "Edit"), (.runAgain, "Run Again"), (.details, "Show Details"), (.clear, "Clear"), (.remove, "Remove"),
            ] {
                XCTAssertEqual(try label(which), "\(name), Obsidian, Meetings")
            }
            XCTAssertTrue(try label(.toggle).hasPrefix("Obsidian, Folder \u{201C}Meetings\u{201D}"))
        }

        func testTheSwitch() async throws {
            try await store.addWebhook(settings)
            try control(.toggle).toggle().tap()
            XCTAssertEqual(hook?.isEnabled, false)
        }

        func testAHookWhoseTextHasChangedIsPaused() async throws {
            try await store.addWebhook(settings)
            XCTAssertFalse(shows(.paused))
            settings.builtInHooks.hooks[0].consent = 0
            XCTAssertTrue(shows(.paused))
            XCTAssertTrue(try control(.toggle).isDisabled())
            XCTAssertFalse(try control(.toggle).toggle().isOn())
            XCTAssertFalse(try control(.edit).isDisabled())
        }

        func testRemove() async throws {
            try await store.addWebhook(settings)
            try control(.remove).button().tap()
            XCTAssertNil(hook)
        }

        func testAnUnreadableEntryIsKeptUntilItIsRemoved() throws {
            settings.builtInHooks.unreadable = [BuiltInHookList.Unreadable(json: Data(#"{"builtin":"webhook"}"#.utf8))]
            let row = try section().inspect().find(UnreadableHookRow.self)
            XCTAssertNoThrow(try row.find(text: "Webhook"))
            try row.find(viewWithAccessibilityIdentifier: A11yID.hookUnreadableRemoveButton(0)).button().tap()
            XCTAssertTrue(settings.builtInHooks.unreadable.isEmpty)
        }

        func testAChangeThatWaitsOrFailedIsSaid() async throws {
            let hook = try await store.addWebhook(settings)
            model.edit(hook)
            let form = try XCTUnwrap(model.form)
            await waitFor { form.phase == .editing }
            form.draft.destination.secret = "new"
            store.keychain.askAboutEverything()
            let saving = model.save(form)
            await waitFor { [store] in store.keychain.waiting == 1 }
            model.closeForm()
            XCTAssertTrue(try control(.saving).text().string().hasPrefix("Your change is being saved."))
            store.keychain.refuse(writes: true)
            store.keychain.answerEverything()
            await saving?.value
            XCTAssertTrue(try control(.saving).text().string().hasPrefix("Not saved: the Keychain"))
        }

        // MARK: - Failures

        func testAFailureSaysWhyAndWhatHelps() async throws {
            try await store.addWebhook(settings)
            XCTAssertFalse(shows(.runAgain))
            await fail("webhook: the server answered HTTP 401, so this was not tried again\n")
            let text = try control(.status).text().string()
            XCTAssertTrue(text.hasPrefix("1 failed. Last, "), text)
            XCTAssertTrue(text.hasSuffix(": the server answered HTTP 401, so this was not tried again."), text)
            XCTAssertEqual(try control(.advice).text().string(), "Check the secret under Edit, then run it again.")
            try control(.edit).button().tap()
            XCTAssertEqual(model.form?.hook?.id, hook?.id)
            model.closeForm()
            try control(.details).button().tap()
            XCTAssertEqual(model.details?.id, hook?.id)
            XCTAssertEqual(model.details?.name, "Webhook")
            try control(.clear).button().tap()
            XCTAssertEqual(dispatcher.counts.failed, 0)
        }

        func testRunAgain() async throws {
            try await store.addWebhook(settings)
            await fail("")
            try control(.runAgain).button().tap()
            XCTAssertNil(model.askingAgain, "nothing has changed")
            await programs.waitForStarts(2)
        }

        /// Failures from before a change, `older` of them, and `newer` ones after it.
        private func askAboutOlder(_ older: Int = 1, newer: Int = 1) async throws -> InspectableView<ViewType.Alert> {
            let hook = try await store.addWebhook(settings)
            for count in 1 ... older {
                await fail("", count: count)
            }
            try await settings.changeBuiltInHook(
                hook.id, to: .webhook(notes: true, transcript: false), events: hook.events, destination: store.address,
            )
            for count in 0 ..< newer {
                await fail("", count: older + count + 1)
            }
            try control(.runAgain).button().tap()
            XCTAssertFalse(isAnythingOnItsWay, "sent before the user was asked")
            return try section().inspect().find(BuiltInHookRows.self).find(ViewType.Alert.self)
        }

        func testOlderEventsGoOutOnlyWhenTheUserSaysSo() async throws {
            let alert = try await askAboutOlder()
            XCTAssertEqual(try alert.title().string(), "Run 1 older event with the new settings?")
            try alert.actions().find(button: "Run Only the Newer One").tap()
            await programs.waitForStarts(3)
            programs.endNext(.succeeded)
            await waitFor { [dispatcher] in dispatcher?.counts.running == 0 }
            XCTAssertEqual(programs.started.count, 3)
            XCTAssertEqual(dispatcher.counts.failed, 1, "the older one is kept")
        }

        /// One of one kind and two of the other, so that no count stands for both.
        func testTheQuestionCountsTheOlderEvents() async throws {
            let alert = try await askAboutOlder(2)
            XCTAssertEqual(try alert.title().string(), "Run 2 older events with the new settings?")
            XCTAssertEqual(try alert.message().text().string(), HookStatusText.olderExplained(2))
        }

        func testTheOtherAnswerCountsTheNewerEvents() async throws {
            let alert = try await askAboutOlder(newer: 2)
            XCTAssertNoThrow(try alert.actions().find(button: "Run Only the Newer Ones"))
        }

        func testOlderEventsCanGoOutWithTheNewSettings() async throws {
            let alert = try await askAboutOlder(newer: 0)
            for count in [0, 1] {
                XCTAssertThrowsError(try alert.actions().find(button: HookStatusText.onlyNewer(count)))
            }
            try alert.actions().find(button: "Run with New Settings").tap()
            await programs.waitForStarts(2)
            XCTAssertEqual(dispatcher.counts.failed, 0)
        }

        /// Presses a button of the question. SwiftUI closes the alert as well, and
        /// does not say which of the two comes first.
        private func answer(_ alert: InspectableView<ViewType.Alert>, _ button: String, closingFirst: Bool) throws {
            if closingFirst { try alert.dismiss() }
            try alert.actions().find(button: button).tap()
            if !closingFirst { try alert.dismiss() }
        }

        /// What is on its way, and not `programs.started`: a start takes a turn.
        private var isAnythingOnItsWay: Bool {
            dispatcher.counts.running + dispatcher.counts.waiting > 0
        }

        func testAnAnswerAfterAnotherChangeAsksAgainOnceTheAlertHasClosed() async throws {
            try await answerAfterAnotherChange(closingFirst: true)
        }

        func testAnAnswerAfterAnotherChangeAsksAgainBeforeTheAlertHasClosed() async throws {
            try await answerAfterAnotherChange(closingFirst: false)
        }

        /// The answer was about other settings than the ones it would run with. With
        /// older failures alone, so that these are the same before and after.
        private func answerAfterAnotherChange(closingFirst: Bool) async throws {
            let alert = try await askAboutOlder(newer: 0)
            let asked = try XCTUnwrap(model.askingAgain)
            try await settings.changeBuiltInHook(
                asked.hook.id, to: .webhook(notes: true, transcript: true), events: store.both, destination: store.address,
            )
            try answer(alert, "Run with New Settings", closingFirst: closingFirst)
            XCTAssertFalse(isAnythingOnItsWay, "sent with settings nobody was asked about")
            await waitFor { [model] in model?.askingAgain.map { $0.hook != asked.hook } ?? false }
            XCTAssertEqual(model.askingAgain?.older, asked.older, "test premise")
            XCTAssertEqual(model.askingAgain?.hook, hook)
            // And the second question can be answered.
            let second = try section().inspect().find(BuiltInHookRows.self).find(ViewType.Alert.self)
            try answer(second, "Run with New Settings", closingFirst: closingFirst)
            XCTAssertTrue(isAnythingOnItsWay)
            XCTAssertNil(model.askingAgain)
        }

        func testAnAnswerAfterAnotherFailureAsksAgain() async throws {
            let alert = try await askAboutOlder()
            await fail("", count: 3)
            try answer(alert, "Run Only the Newer One", closingFirst: false)
            XCTAssertFalse(isAnythingOnItsWay)
            await waitFor { [model] in model?.askingAgain?.newer.count == 2 }
        }

        /// With the settings back as they were, the events go where they were to go.
        func testAnAnswerAfterTheChangeWasTakenBackRuns() async throws {
            let alert = try await askAboutOlder(newer: 0)
            let id = try XCTUnwrap(hook?.id)
            try await settings.changeBuiltInHook(
                id, to: .webhook(notes: false, transcript: false), events: store.both, destination: store.address,
            )
            XCTAssertEqual(dispatcher.status(of: id).failures.map(\.isFromBeforeChange), [false], "test premise")
            try answer(alert, "Run with New Settings", closingFirst: false)
            XCTAssertTrue(isAnythingOnItsWay)
            XCTAssertNil(model.askingAgain)
            XCTAssertFalse(shows(.nothingRun))
        }

        /// None of them was in the question: the old one is gone, since a full list
        /// drops its oldest, and another one has failed.
        func testAnAnswerIsNoYesToOtherFailures() async throws {
            let alert = try await askAboutOlder(newer: 0)
            let id = try XCTUnwrap(hook?.id)
            dispatcher.clearFailures(id)
            await fail("", count: 2, failed: 1)
            XCTAssertFalse(shows(.nothingRun))
            try answer(alert, "Run with New Settings", closingFirst: false)
            XCTAssertFalse(isAnythingOnItsWay)
            XCTAssertNil(model.askingAgain)
            XCTAssertTrue(shows(.nothingRun))
            try control(.clear).button().tap()
            XCTAssertFalse(shows(.nothingRun))
            await fail("", count: 3, failed: 1)
            XCTAssertFalse(shows(.nothingRun), "that was about the ones before")
        }

        func testTheLineThatNothingWasRunGoesWithTheNextTry() async throws {
            let alert = try await askAboutOlder(newer: 0)
            try dispatcher.clearFailures(XCTUnwrap(hook).id)
            await fail("", count: 2, failed: 1)
            try answer(alert, "Run with New Settings", closingFirst: false)
            XCTAssertTrue(shows(.nothingRun))
            try control(.runAgain).button().tap()
            await programs.waitForStarts(3)
            programs.endNext(.exited(1), errorOutput: "")
            await waitFor { [dispatcher] in dispatcher?.counts.failed == 1 }
            XCTAssertFalse(shows(.nothingRun))
        }

        /// Some were run, so the line would be untrue, although the one it was about
        /// is still there. A question that is cancelled runs nothing and leaves it.
        func testTheLineThatNothingWasRunGoesWhenOnlyTheNewerOnesRun() async throws {
            let alert = try await askAboutOlder(newer: 0)
            let id = try XCTUnwrap(hook?.id)
            dispatcher.clearFailures(id)
            await fail("", count: 2, failed: 1)
            try answer(alert, "Run with New Settings", closingFirst: false)
            try await settings.changeBuiltInHook(
                id, to: .webhook(notes: true, transcript: true), events: store.both, destination: store.address,
            )
            await fail("", count: 3, failed: 2)
            try control(.runAgain).button().tap()
            let question = try section().inspect().find(BuiltInHookRows.self).find(ViewType.Alert.self)
            try question.dismiss()
            XCTAssertTrue(shows(.nothingRun))
            try control(.runAgain).button().tap()
            let second = try section().inspect().find(BuiltInHookRows.self).find(ViewType.Alert.self)
            try answer(second, "Run Only the Newer One", closingFirst: false)
            XCTAssertTrue(isAnythingOnItsWay)
            XCTAssertEqual(dispatcher.counts.failed, 1, "the one the line was about is kept")
            XCTAssertFalse(shows(.nothingRun))
        }

        /// With nothing left there is nothing to say, now or at the next failure.
        func testAnAnswerForFailuresThatAreGoneSaysNothing() async throws {
            let alert = try await askAboutOlder()
            try dispatcher.clearFailures(XCTUnwrap(hook).id)
            try answer(alert, "Run Only the Newer One", closingFirst: false)
            XCTAssertFalse(isAnythingOnItsWay)
            XCTAssertNil(model.askingAgain)
            XCTAssertFalse(shows(.nothingRun))
            await fail("", count: 3, failed: 1)
            XCTAssertFalse(shows(.nothingRun))
        }

        /// SwiftUI reports the end of the first alert once more, when the second is
        /// open already.
        func testTheEndOfTheFirstQuestionDoesNotCloseTheSecond() async throws {
            let first = try await askAboutOlder()
            await fail("", count: 3)
            try answer(first, "Run Only the Newer One", closingFirst: true)
            await waitFor { [model] in model?.askingAgain?.newer.count == 2 }
            try first.dismiss()
            XCTAssertEqual(model.askingAgain?.newer.count, 2)
            try section().inspect().find(BuiltInHookRows.self).find(ViewType.Alert.self).dismiss()
            XCTAssertNil(model.askingAgain)
        }

        /// Cancel, and Run Again at once: the second asks about the same, and the
        /// end of the first is still to come.
        func testTheEndOfTheFirstQuestionDoesNotCloseTheSameOneAskedAgain() async throws {
            let first = try await askAboutOlder()
            try first.dismiss()
            XCTAssertNil(model.askingAgain)
            try control(.runAgain).button().tap()
            XCTAssertNotNil(model.askingAgain, "test premise")
            try first.dismiss()
            XCTAssertNotNil(model.askingAgain)
            try section().inspect().find(BuiltInHookRows.self).find(ViewType.Alert.self).dismiss()
            XCTAssertNil(model.askingAgain)
        }

        /// Each hook has a line of its own: what is done to another one, or not run
        /// for it, leaves it.
        func testTheLineThatNothingWasRunBelongsToItsHook() async throws {
            let alert = try await askAboutOlder(newer: 0)
            let first = try XCTUnwrap(hook)
            dispatcher.clearFailures(first.id)
            await fail("", count: 2, failed: 1)
            let second = try await store.addWebhook(settings)
            // One event for both hooks.
            await fail("", count: 4, failed: 2)
            programs.endNext(.exited(1), errorOutput: "")
            await waitFor { [dispatcher] in dispatcher?.counts.failed == 3 }
            try answer(alert, "Run with New Settings", closingFirst: false)
            XCTAssertTrue(shows(.nothingRun))
            XCTAssertFalse(shows(.nothingRun, 1), "it is about the first")

            let gone = HooksSettingsModel.RunAgainQuestion(hook: second, older: [UUID()], newer: [])
            model.runAgain(gone, includingOlder: true)
            XCTAssertTrue(shows(.nothingRun) && shows(.nothingRun, 1), "a late answer on each")
            try control(.clear, 1).button().tap()
            XCTAssertFalse(shows(.nothingRun, 1))
            XCTAssertTrue(shows(.nothingRun))

            model.runAgain(second)
            XCTAssertTrue(shows(.nothingRun))
            try control(.clear).button().tap()
            XCTAssertFalse(shows(.nothingRun))
        }

        /// A full list drops its oldest failure for a new event. With it go the
        /// buttons, so nobody could take the line away.
        func testTheLineThatNothingWasRunGoesWithTheFailuresItIsAbout() async throws {
            let alert = try await askAboutOlder(newer: 0)
            try dispatcher.clearFailures(XCTUnwrap(hook).id)
            await fail("", count: 2, failed: 1)
            try answer(alert, "Run with New Settings", closingFirst: false)
            for _ in 1 ..< HookDispatcher.limit {
                send()
            }
            XCTAssertTrue(shows(.nothingRun))
            XCTAssertEqual(dispatcher.counts.failed, 1, "test premise")
            send()
            XCTAssertEqual(dispatcher.counts.failed, 0, "test premise")
            XCTAssertFalse(shows(.nothingRun))
            await programs.waitForStarts(3)
            programs.endNext(.exited(1), errorOutput: "")
            await waitFor { [dispatcher] in dispatcher?.counts.failed == 1 }
            XCTAssertFalse(shows(.nothingRun), "that was about the one before")
        }

        func testNothingIsKeptOfARemovedHook() async throws {
            let alert = try await askAboutOlder(newer: 0)
            try dispatcher.clearFailures(XCTUnwrap(hook).id)
            await fail("", count: 2, failed: 1)
            try answer(alert, "Run with New Settings", closingFirst: false)
            XCTAssertFalse(model.nothingRun.isEmpty, "test premise")
            try control(.remove).button().tap()
            XCTAssertTrue(model.nothingRun.isEmpty)
        }

        /// They said no to the older ones, and these are the ones that are left.
        func testTheNewerOnesAloneAreNotTheOlderOnesAfterTheChangeWasTakenBack() async throws {
            _ = try await askAboutOlder(newer: 0)
            let asked = try XCTUnwrap(model.askingAgain)
            try await settings.changeBuiltInHook(
                asked.hook.id, to: .webhook(notes: false, transcript: false), events: store.both, destination: store.address,
            )
            XCTAssertEqual(dispatcher.status(of: asked.hook.id).failures.map(\.isFromBeforeChange), [false], "test premise")
            model.runAgain(asked, includingOlder: false)
            XCTAssertFalse(isAnythingOnItsWay)
            XCTAssertTrue(shows(.nothingRun))
        }

        // MARK: - The same script twice

        func testAddingTheScriptOfAReadyMadeHookSaysThatBothRun() async throws {
            XCTAssertNil(model.readyMade(at: "/hooks/webhook.sh"))
            try await store.addWebhook(settings)
            XCTAssertEqual(model.readyMade(at: "/hooks/webhook.sh"), .webhook)
            let path = try makeExecutableScript(in: makeTempDirectory(prefix: "hook_add"), name: "webhook.sh", body: "true")
            let model = HooksSettingsModel(settings: settings, dispatcher: dispatcher, questions: .idle) { URL(fileURLWithPath: path) }
            await model.pick()?.value
            let alert = try HooksSettingsSection(model: model).inspect().find(ViewType.Alert.self) { try $0.title().string().contains("webhook.sh") }
            XCTAssertTrue(try alert.message().text().string().contains("has the same name as this program. If it is the same script, both"))
        }
    }
#endif
