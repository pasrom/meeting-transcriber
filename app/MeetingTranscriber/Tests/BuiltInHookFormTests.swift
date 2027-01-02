#if !APPSTORE
    @testable import Automation
    @testable import Core
    @testable import MeetingTranscriber
    import os
    import XCTest

    /// The form of a ready-made hook without its view: what is saved and when, and
    /// what happens while the Keychain waits for the user.
    @MainActor
    final class BuiltInHookFormTests: XCTestCase {
        private let store = BuiltInHookStore()
        private let actions = StandInHookActions()
        private let notes = HookPayload.Event.notesFinished.rawValue
        // swiftlint:disable implicitly_unwrapped_optional
        private var settings: AppSettings!
        private var model: HooksSettingsModel!
        // swiftlint:enable implicitly_unwrapped_optional

        override func setUp() async throws {
            try await super.setUp()
            settings = store.reload()
            model = HooksSettingsModel(
                settings: settings,
                dispatcher: HookDispatcher(hooks: { [] }, notifier: SilentNotifier(), run: FakeHookPrograms().run),
                questions: .idle, formActions: actions.actions,
            ) { nil }
        }

        override func tearDown() async throws {
            store.keychain.answerEverything()
            model = nil
            settings = nil
            try await super.tearDown()
        }

        private func newForm(_ kind: BuiltInHookKind) throws -> BuiltInHookForm {
            model.add(kind)
            return try XCTUnwrap(model.form)
        }

        /// The form of a webhook on the list, with its address.
        private func webhookForm() async throws -> BuiltInHookForm {
            try await model.edit(store.addWebhook(settings))
            let form = try XCTUnwrap(model.form)
            await waitFor { form.phase == .editing }
            return form
        }

        private var webhook: BuiltInHook? {
            settings.builtInHooks.hooks.first
        }

        // MARK: - Adding

        func testAFolderHookIsAddedAndTurnedOn() async throws {
            actions.folder = URL(fileURLWithPath: "/a/Notes")
            let form = try newForm(.copyNotes)
            XCTAssertFalse(form.canSave)
            XCTAssertNil(form.visibleProblem, "nobody has filled it in yet")
            await form.chooseFolder()?.value
            form.draft.includesTranscript = true
            XCTAssertEqual(form.saveLabel, "Add and Turn On")
            XCTAssertEqual(settings.builtInHooks.hooks, [], "added before the user agreed")

            await model.save(form)?.value

            XCTAssertNil(model.form)
            XCTAssertEqual(webhook?.settings, .copyNotes(folder: "/a/Notes", transcript: true))
            XCTAssertEqual(webhook?.isEnabled, true)
            XCTAssertEqual(webhook?.hasConsent, true)
        }

        func testClosingTheFolderDialogChangesNothing() async throws {
            let form = try newForm(.obsidian)
            form.draft.folder = "/a"
            await form.chooseFolder()?.value
            XCTAssertEqual(form.draft.folder, "/a")
            XCTAssertFalse(form.isChoosing)
        }

        func testCancelWhileTheKeychainWaitsAddsNothing() async throws {
            let form = try newForm(.webhook)
            form.draft.destination = store.address
            store.keychain.askAboutEverything()
            let saving = model.save(form)
            await waitFor { [store] in store.keychain.waiting == 1 }
            XCTAssertEqual(form.phase, .saving)
            XCTAssertFalse(form.canSave)

            model.closeForm()
            XCTAssertNil(model.form)
            store.keychain.answerEverything()
            await saving?.value

            XCTAssertEqual(settings.builtInHooks.hooks, [])
        }

        func testAFailedAddStaysOpenAndSaysWhy() async throws {
            let form = try newForm(.webhook)
            form.draft.destination = store.address
            store.keychain.refuse(writes: true)

            await model.save(form)?.value

            XCTAssertIdentical(model.form, form)
            XCTAssertEqual(form.visibleProblem, .keychain)
            XCTAssertEqual(form.draft.destination, store.address, "nothing has to be typed again")
            store.keychain.refuse()
            await model.save(form)?.value
            XCTAssertNil(model.form)
            XCTAssertEqual(settings.builtInHooks.hooks.count, 1)
        }

        // MARK: - Changing

        func testTheAddressIsReadBeforeAnythingCanBeChanged() async throws {
            let hook = try await store.addWebhook(settings)
            // Read anew, as after a start of the app.
            settings = store.reload()
            model = HooksSettingsModel(settings: settings, dispatcher: model.dispatcher, questions: .idle, formActions: actions.actions) { nil }
            store.keychain.ask(about: store.account(hook))
            model.edit(hook)
            let form = try XCTUnwrap(model.form)
            XCTAssertEqual(form.phase, .reading)
            XCTAssertFalse(form.canSave)
            XCTAssertFalse(form.canTest)

            store.keychain.answerEverything()
            await waitFor { form.phase == .editing }

            XCTAssertEqual(form.draft.destination, store.address)
            XCTAssertFalse(form.isAddressMissing)
            XCTAssertFalse(form.needsConsent)
            XCTAssertEqual(form.saveLabel, "Save")
            XCTAssertFalse(store.keychain.calls.contains(where: \.onMainThread))
        }

        /// Without the old address nobody can say that it is the same one.
        func testWithoutTheOldAddressTheUserAgreesAgain() async throws {
            let hook = try await store.addWebhook(settings)
            store.keychain[store.account(hook)] = nil
            settings = store.reload()
            model = HooksSettingsModel(settings: settings, dispatcher: model.dispatcher, questions: .idle, formActions: actions.actions) { nil }
            model.edit(hook)
            let form = try XCTUnwrap(model.form)
            await waitFor { form.phase == .editing }
            XCTAssertTrue(form.isAddressMissing)
            form.draft.destination = store.address
            XCTAssertEqual(form.saveLabel, "Agree and Save")
        }

        func testMoreThanBeforeNeedsConsentAgain() async throws {
            let form = try await webhookForm()
            form.draft.destination.secret = "other"
            XCTAssertEqual(form.saveLabel, "Save")
            form.draft.includesNotes = true
            XCTAssertEqual(form.saveLabel, "Agree and Save")
            form.draft.includesNotes = false
            form.draft.destination.url = "https://other.example.com"
            XCTAssertEqual(form.saveLabel, "Agree and Save")
        }

        func testAnotherAddressClearsTheSecretAndSaysSo() async throws {
            let form = try await webhookForm()
            form.draft.destination.url += "x"
            XCTAssertNil(form.draft.destination.secret)
            XCTAssertTrue(form.hasLostSecret)
            form.draft.destination.url += "y"
            XCTAssertTrue(form.hasLostSecret)
            form.draft.destination.secret = "n"
            XCTAssertFalse(form.hasLostSecret)
            form.draft.destination.secret = ""
            XCTAssertFalse(form.hasLostSecret, "the user has emptied it")
        }

        /// The number of its text went up, so it is off until the user has read it.
        func testAPausedHookIsTurnedOnByAgreeing() async throws {
            try await store.addWebhook(settings)
            settings.builtInHooks.hooks[0].consent = 0
            settings.builtInHooks.hooks[0].isEnabled = false
            try model.edit(XCTUnwrap(webhook))
            let form = try XCTUnwrap(model.form)
            await waitFor { form.phase == .editing }
            XCTAssertTrue(form.needsConsent)
            XCTAssertEqual(form.saveLabel, "Agree and Turn On")

            await model.save(form)?.value

            XCTAssertEqual(webhook?.hasConsent, true)
            XCTAssertEqual(webhook?.isEnabled, true)
        }

        /// A hook that was switched off stays off when its settings change.
        func testAChangeDoesNotTurnAHookOn() async throws {
            let form = try await webhookForm()
            try settings.setBuiltInHook(XCTUnwrap(webhook).id, enabled: false)
            form.draft.includesNotes = true
            await model.save(form)?.value
            XCTAssertEqual(webhook?.settings, .webhook(notes: true, transcript: false))
            XCTAssertEqual(webhook?.isEnabled, false)
        }

        // MARK: - A form that is no longer the newest

        /// The user agreed to less since, so "Save" would bring back what they
        /// turned off, without a word.
        func testAFormWhoseHookHasChangedSavesNothing() async throws {
            let form = try await webhookForm()
            XCTAssertTrue(form.canSave)
            let changes: [(String, () async throws -> Void)] = [
                ("text", { [settings, webhook, store] in
                    try await settings?.changeBuiltInHook(
                        XCTUnwrap(webhook).id, to: .webhook(notes: true, transcript: false), events: store.both, destination: store.address,
                    )
                }),
                ("event", { [settings, webhook, store, notes] in
                    try await settings?.changeBuiltInHook(
                        XCTUnwrap(webhook).id, to: .webhook(notes: false, transcript: false), events: [notes], destination: store.address,
                    )
                }),
                ("address", { [settings, webhook, store] in
                    try await settings?.changeBuiltInHook(
                        XCTUnwrap(webhook).id, to: .webhook(notes: false, transcript: false), events: store.both,
                        destination: HookDestination(url: "https://b.example.com"),
                    )
                }),
                ("removed", { [settings, webhook] in try settings?.removeBuiltInHook(XCTUnwrap(webhook).id) }),
            ]
            let before = settings.builtInHooks
            for (name, change) in changes {
                settings.builtInHooks = before
                XCTAssertFalse(form.isOutdated, name)
                try await change()
                let now = settings.builtInHooks
                XCTAssertNotEqual(now, before, "test premise: \(name)")
                XCTAssertTrue(form.isOutdated, name)
                XCTAssertFalse(form.canSave, name)
                XCTAssertNil(model.save(form), name)
                XCTAssertEqual(settings.builtInHooks, now, name)
            }
        }

        func testSwitchingTheHookOffDoesNotOutdateItsForm() async throws {
            let form = try await webhookForm()
            try settings.setBuiltInHook(XCTUnwrap(webhook).id, enabled: false)
            XCTAssertTrue(form.canSave)
        }

        /// The buttons of a sheet can still be pressed while it moves away.
        func testAClosedOrReplacedFormSavesNothing() throws {
            let closed = try newForm(.obsidian)
            closed.draft.folder = "/a"
            model.closeForm()
            XCTAssertNil(model.save(closed))
            let replaced = try newForm(.obsidian)
            replaced.draft.folder = "/b"
            _ = try newForm(.copyNotes)
            XCTAssertNil(model.save(replaced))
            XCTAssertEqual(settings.builtInHooks.hooks, [])
        }

        // MARK: - While the Keychain waits

        /// The closed form of a change that waits, with a new secret in it.
        private func closeWhileSaving() async throws -> (BuiltInHookForm, Task<Void, Never>?) {
            let form = try await webhookForm()
            form.draft.destination.secret = "new"
            store.keychain.askAboutEverything()
            let saving = model.save(form)
            await waitFor { [store] in store.keychain.waiting == 1 }
            model.closeForm()
            XCTAssertNil(model.form)
            return (form, saving)
        }

        func testAChangeGoesOnBehindAClosedForm() async throws {
            let (form, saving) = try await closeWhileSaving()
            let hook = try XCTUnwrap(webhook)
            XCTAssertIdentical(model.unsaved[hook.id], form)
            // Switching off does not wait.
            settings.setBuiltInHook(hook.id, enabled: false)
            XCTAssertEqual(webhook?.isEnabled, false)

            store.keychain.answerEverything()
            await saving?.value

            XCTAssertNil(model.unsaved[hook.id])
            let saved = try await settings.destination(of: XCTUnwrap(webhook))
            XCTAssertEqual(saved?.secret, "new")
            XCTAssertEqual(webhook?.isEnabled, false)
        }

        func testAFailureBehindAClosedFormIsKeptForTheNextEdit() async throws {
            let (form, saving) = try await closeWhileSaving()
            let hook = try XCTUnwrap(webhook)
            store.keychain.refuse(writes: true)
            store.keychain.answerEverything()
            await saving?.value

            XCTAssertNil(model.form, "it does not jump open")
            XCTAssertEqual(model.unsaved[hook.id]?.problem, .keychain)
            model.edit(hook)
            XCTAssertIdentical(model.form, form)
            XCTAssertEqual(form.draft.destination.secret, "new")
            model.closeForm()
            XCTAssertNil(model.unsaved[hook.id], "cancelled, so given up")
        }

        func testRemovingDoesNotWait() async throws {
            let (_, saving) = try await closeWhileSaving()
            let hook = try XCTUnwrap(webhook)
            model.remove(hook)
            XCTAssertEqual(settings.builtInHooks.hooks, [])
            store.keychain.answerEverything()
            await saving?.value
            XCTAssertEqual(settings.builtInHooks.hooks, [])
            XCTAssertNil(model.unsaved[hook.id])
        }

        // MARK: - The test

        func testATestUsesWhatIsInTheFields() async throws {
            let form = try newForm(.webhook)
            form.sendTest()
            XCTAssertEqual(form.test, .idle, "there is no address")
            form.draft.destination = HookDestination(url: " https://a ", secret: "s")
            form.draft.includesNotes = true
            actions.result = .worked(seconds: 0.4)
            form.sendTest()
            XCTAssertEqual(form.test, .running)
            await waitFor { form.test != .running }
            XCTAssertEqual(form.test, .ended(.worked(seconds: 0.4)))
            XCTAssertEqual(actions.tested.map(\.settings), [.webhook(notes: true, transcript: false)])
            XCTAssertEqual(actions.tested.map(\.destination), [HookDestination(url: "https://a", secret: "s")])
            XCTAssertEqual(settings.builtInHooks.hooks, [], "a test adds nothing")
        }

        /// A result is about what was in the fields then, so it goes with them.
        func testAChangeOfTheFieldsEndsTheTest() async throws {
            let form = try newForm(.webhook)
            form.draft.destination.url = "https://a"
            actions.holdsTests = true
            form.sendTest()
            await waitFor { [actions] in actions.tested.count == 1 }

            form.draft.destination.url = "https://b"

            XCTAssertEqual(form.test, .idle)
            await waitFor { [actions] in actions.stopped == 1 }
            XCTAssertEqual(actions.stopped, 1)
            XCTAssertEqual(form.test, .idle, "the stopped one has no result")
        }

        func testClosingTheFormStopsTheTest() async throws {
            let form = try newForm(.webhook)
            form.draft.destination.url = "https://a"
            actions.holdsTests = true
            form.sendTest()
            await waitFor { [actions] in actions.tested.count == 1 }
            model.closeForm()
            await waitFor { [actions] in actions.stopped == 1 }
            XCTAssertEqual(actions.stopped, 1)
        }

        // MARK: - Notes

        func testTheFolderIsLookedAtAsSoonAsItIsKnown() async throws {
            actions.finding = .networkVolume
            let form = try newForm(.obsidian)
            XCTAssertNil(form.folderFinding)
            form.draft.folder = "/Volumes/a"
            await waitFor { form.folderFinding != nil }
            XCTAssertEqual(form.folderFinding, .networkVolume)
            XCTAssertTrue(form.canSave, "a disk can be away for a while")
            XCTAssertEqual(actions.looks, [.init(path: "/Volumes/a", onMainThread: false)])
        }

        /// "Connect the disk first", and then they have.
        func testChoosingTheSameFolderLooksAgain() async throws {
            actions.finding = .missing
            actions.folder = URL(fileURLWithPath: "/Volumes/a")
            let form = try newForm(.obsidian)
            await form.chooseFolder()?.value
            await waitFor { form.folderFinding == .missing }
            actions.finding = nil
            await form.chooseFolder()?.value
            await waitFor { form.folderFinding == nil }
            await waitFor { [actions] in actions.looks.count == 2 }
        }

        /// The yes and the result of a test were for exactly the folder that was
        /// shown. To `String` these two are the same.
        func testAFolderWithAnotherSpellingOfAnAccentIsAnotherOne() async throws {
            actions.finding = .missing
            let form = try newForm(.obsidian)
            let folders = try ["/Volumes/%C3%A9", "/Volumes/e%CC%81"].map { try XCTUnwrap(URL(string: "file://\($0)")) }
            XCTAssertNotEqual(Array(folders[0].path.utf8), Array(folders[1].path.utf8), "test premise")
            for folder in folders {
                form.sendTest()
                await waitFor { form.test != .running }
                actions.folder = folder
                await form.chooseFolder()?.value
                XCTAssertEqual(Array(form.draft.folder.utf8), Array(folder.path.utf8))
                XCTAssertEqual(form.test, .idle, "the result was for another folder")
                // The look at it has ended then, so the next one does not join it.
                await waitFor { form.folderFinding == .missing }
                XCTAssertEqual(form.folderFinding, .missing)
            }
            await waitFor { [actions] in actions.looks(at: folders[0].path) == 2 }
            XCTAssertEqual(actions.looks(at: folders[0].path), 2, "one when it was chosen, and one after the test that worked")
            XCTAssertEqual(actions.looks(at: folders[1].path), 1)
        }

        /// Like one that is closed: nobody reads what it would still be told.
        func testASavedFormNoLongerWaitsForTheDisk() async {
            let (findings, disk) = HookFolderLooks.Findings.makeStream()
            let ended = expectation(description: "the form has stopped waiting")
            disk.onTermination = { _ in ended.fulfill() }
            var hanging = actions.actions
            hanging.findings = { _ in findings }
            let form = BuiltInHookForm(.obsidian, settings: settings, actions: hanging)
            form.draft.folder = "/Volumes/a"
            let saved = await form.save()?.value
            XCTAssertTrue(saved ?? false)
            await fulfillment(of: [ended], timeout: 10)
        }

        func testATestThatWorkedLooksAgain() async throws {
            actions.finding = .missing
            let form = try newForm(.obsidian)
            form.draft.folder = "/Volumes/a"
            await waitFor { form.folderFinding == .missing }
            actions.result = .failed(reason: "a")
            form.sendTest()
            await waitFor { form.test == .ended(.failed(reason: "a")) }
            XCTAssertEqual(form.folderFinding, .missing)
            (actions.result, actions.finding) = (.worked(seconds: 1), nil)
            form.sendTest()
            await waitFor { form.folderFinding == nil }
            XCTAssertEqual(form.test, .ended(.worked(seconds: 1)), "the result stays")
            await waitFor { [actions] in actions.looks.count >= 2 }
            XCTAssertEqual(actions.looks.count, 2, "a failed one says nothing new about the folder")
        }

        func testOnlyAHookThatWritesIntoTheFolderIsSaidToShareIt() async throws {
            let id = try await settings.addBuiltInHook(.copyNotes(folder: "/", transcript: false), events: [notes])
            let form = try newForm(.obsidian)
            XCTAssertNil(form.sharingKind, "none is chosen yet")
            form.draft.folder = "/"
            XCTAssertEqual(form.sharingKind, .copyNotes)
            settings.setBuiltInHook(id, enabled: false)
            XCTAssertNil(form.sharingKind, "it is off")
            settings.setBuiltInHook(id, enabled: true)
            settings.builtInHooks.hooks[0].consent = 0
            XCTAssertNil(form.sharingKind, "it is paused")
        }

        func testTheSameFolderIsSaidForAnotherKindAndRefusedForItsOwn() async throws {
            try await settings.addBuiltInHook(.copyNotes(folder: "/a/", transcript: false), events: [notes])
            let other = try newForm(.obsidian)
            other.draft.folder = "/a"
            XCTAssertEqual(other.sharingKind, .copyNotes)
            XCTAssertTrue(other.canSave)
            let same = try newForm(.copyNotes)
            same.draft.folder = "/a"
            XCTAssertNil(same.sharingKind)
            await model.save(same)?.value
            XCTAssertEqual(same.visibleProblem, .sameFolder)
            XCTAssertIdentical(model.form, same)
        }

        func testTheSameScriptAddedByHandIsSaid() throws {
            settings.addHook(at: "/hooks/obsidian/obsidian.sh")
            XCTAssertTrue(try newForm(.obsidian).isAlsoOwn)
            XCTAssertFalse(try newForm(.webhook).isAlsoOwn)
        }
    }

    /// Stands in for the folder dialog, the script of a test and the disk.
    @MainActor
    final class StandInHookActions {
        struct Look: Equatable {
            let path: String
            let onMainThread: Bool
        }

        var folder: URL?
        var result = BuiltInHookTest.Result.worked(seconds: 1)
        var holdsTests = false
        private(set) var tested: [(settings: BuiltInHookSettings, destination: HookDestination?)] = []
        private(set) var stopped = 0
        private let waiting = HookFolderLooks()
        private let disk = OSAllocatedUnfairLock(initialState: (finding: HookFolderFinding?.none, looks: [Look]()))

        var finding: HookFolderFinding? {
            get { disk.withLock(\.finding) }
            set { disk.withLock { $0.finding = newValue } }
        }

        var looks: [Look] {
            disk.withLock(\.looks)
        }

        /// How often it was looked at, told by the bytes of the path.
        func looks(at path: String) -> Int {
            looks.count { Array($0.path.utf8) == Array(path.utf8) }
        }

        var actions: BuiltInHookForm.Actions {
            .init(
                choose: { self.folder },
                test: { settings, destination in
                    self.tested.append((settings, destination))
                    if self.holdsTests {
                        try? await Task.sleep(for: .seconds(HeldFake.noLimit))
                        self.stopped += 1
                    }
                    return self.result
                },
                findings: { [disk, waiting] path in
                    waiting.findings(at: path) { path in
                        disk.withLock { state in
                            state.looks.append(Look(path: path, onMainThread: Thread.isMainThread))
                            return state.finding
                        }
                    }
                },
            )
        }
    }
#endif
