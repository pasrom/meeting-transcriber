#if !APPSTORE
    @testable import Automation
    @testable import Core
    @testable import MeetingTranscriber
    import SwiftUI
    import ViewInspector
    import XCTest

    /// The sheet of a ready-made hook, one test per control.
    @MainActor
    final class BuiltInHookFormViewTests: XCTestCase {
        private let store = BuiltInHookStore()
        private let actions = StandInHookActions()
        // swiftlint:disable:next implicitly_unwrapped_optional
        private var settings: AppSettings!
        private var saves = 0
        private var closes = 0

        override func setUp() async throws {
            try await super.setUp()
            settings = store.reload()
        }

        override func tearDown() async throws {
            store.keychain.answerEverything()
            settings = nil
            try await super.tearDown()
        }

        private func form(_ kind: BuiltInHookKind) -> BuiltInHookForm {
            BuiltInHookForm(kind, settings: settings, actions: actions.actions)
        }

        private func view(_ form: BuiltInHookForm) -> BuiltInHookFormView {
            BuiltInHookFormView(form: form, save: { self.saves += 1 }, close: { self.closes += 1 })
        }

        private func control(_ identifier: String, _ form: BuiltInHookForm) throws -> InspectableView<ViewType.ClassifiedView> {
            try view(form).inspect().find(viewWithAccessibilityIdentifier: identifier)
        }

        private func shows(_ identifier: String, _ form: BuiltInHookForm) -> Bool {
            (try? control(identifier, form)) != nil
        }

        func testTheAddressFieldWritesTheAddressAndClearsTheSecret() throws {
            let form = form(.webhook)
            form.draft.destination = HookDestination(url: "https://a", secret: "s")
            try control(A11yID.hookFormAddressField, form).textField().setInput("https://b")
            XCTAssertEqual(form.draft.destination, HookDestination(url: "https://b"))
            XCTAssertTrue(shows(A11yID.hookFormSecretCleared, form))
        }

        func testTheSecretFieldIsASecureOne() throws {
            let form = form(.webhook)
            form.draft.destination.url = "https://a"
            try control(A11yID.hookFormSecretField, form).secureField().setInput("s3cret")
            XCTAssertEqual(form.draft.destination.secret, "s3cret")
        }

        /// With a prompt of its own and outside a `Form`, a text field leaves its
        /// title out of the accessibility tree.
        func testTheTextFieldsHaveAName() throws {
            let form = form(.webhook)
            XCTAssertEqual(try control(A11yID.hookFormAddressField, form).accessibilityLabel().string(), "Address")
            XCTAssertEqual(try control(A11yID.hookFormSecretField, form).accessibilityLabel().string(), "Secret")
        }

        /// The value too: a label alone would stand in the place of the path.
        func testTheFolderHasANameAndItsPathAsTheValue() throws {
            for (folder, value) in ["": "None chosen", "/a/Notes": "/a/Notes"] {
                let form = form(.obsidian)
                form.draft.folder = folder
                let path = try control(A11yID.hookFormFolder, form)
                XCTAssertEqual(try path.accessibilityLabel().string(), "Folder")
                XCTAssertEqual(try path.accessibilityValue().string(), value)
            }
        }

        func testTheSwitchesOfTheWebhook() throws {
            let form = form(.webhook)
            try control(A11yID.hookFormNotesToggle, form).toggle().tap()
            try control(A11yID.hookFormTranscriptToggle, form).toggle().tap()
            XCTAssertEqual(form.draft.settings, .webhook(notes: true, transcript: true))
            try control(A11yID.hookFormEventToggle("recording.finished"), form).toggle().tap()
            XCTAssertEqual(form.draft.events, store.both)
            try control(A11yID.hookFormEventToggle("notes.finished"), form).toggle().tap()
            XCTAssertEqual(form.draft.events, ["recording.finished"])
            XCTAssertTrue(try control(A11yID.hookFormNotesToggle, form).isDisabled(), "no text goes with that event")
            XCTAssertFalse(shows(A11yID.hookFormEventToggle("transcript.finished"), form), "the script does nothing for it")
        }

        func testTheControlsOfAFolder() async throws {
            let form = form(.copyNotes)
            actions.folder = URL(fileURLWithPath: "/a/Notes")
            try control(A11yID.hookFormChooseButton, form).button().tap()
            await waitFor { !form.draft.folder.isEmpty }
            XCTAssertEqual(try control(A11yID.hookFormFolder, form).text().string(), "/a/Notes")
            try control(A11yID.hookFormTranscriptToggle, form).toggle().tap()
            XCTAssertEqual(form.draft.settings, .copyNotes(folder: "/a/Notes", transcript: true))
            XCTAssertFalse(shows(A11yID.hookFormTranscriptToggle, self.form(.obsidian)))
        }

        /// What the user agrees to is on screen, and follows the switches.
        func testTheConsentTextIsShownForWhatIsSet() throws {
            let form = form(.webhook)
            form.draft.destination.url = "https://a"
            func shown() throws -> [String] {
                try view(form).inspect().find(BuiltInHookConsentBox.self).findAll(ViewType.Text.self).map { try $0.string() }
            }
            for notes in [false, true] {
                form.draft.includesNotes = notes
                XCTAssertEqual(try shown(), [form.consentText.title] + form.consentText.paragraphs)
            }
        }

        func testMoreThanBeforeIsSaidAboveTheText() async throws {
            let hook = try await store.addWebhook(settings)
            let form = BuiltInHookForm(hook, settings: settings, actions: actions.actions)
            XCTAssertTrue(shows(A11yID.hookFormWaiting, form))
            await waitFor { form.phase == .editing }
            XCTAssertFalse(shows(A11yID.hookFormWaiting, form))
            XCTAssertFalse(shows(A11yID.hookFormConsentAgain, form))
            form.draft.includesNotes = true
            XCTAssertTrue(shows(A11yID.hookFormConsentAgain, form))
            XCTAssertEqual(try control(A11yID.hookFormSaveButton, form).button().labelView().text().string(), "Agree and Save")
        }

        func testTheTestButtonSaysWhatItDoes() throws {
            let names: [BuiltInHookKind: String] = [
                .copyNotes: "Write a Test File", .obsidian: "Write a Test File", .webhook: "Send a Test",
            ]
            for kind in BuiltInHookKind.allCases {
                let button = try control(A11yID.hookFormTestButton, form(kind)).button()
                XCTAssertEqual(try button.labelView().text().string(), names[kind])
            }
        }

        func testANoteAboutTheFolderNamesTheTestAsTheButtonDoes() async throws {
            for finding in [HookFolderFinding.iCloudDrive, .unknown] {
                let form = form(.copyNotes)
                actions.finding = finding
                form.draft.folder = "/a"
                await waitFor { form.folderFinding == finding }
                let note = try control(A11yID.hookFormFolderNote, form).label().title().text().string()
                let button = try control(A11yID.hookFormTestButton, form).button().labelView().text().string()
                XCTAssertTrue(note.localizedCaseInsensitiveContains(button), note)
            }
        }

        func testTheTestButtonAndItsResult() async throws {
            let form = form(.webhook)
            XCTAssertTrue(try control(A11yID.hookFormTestButton, form).isDisabled())
            form.draft.destination = store.address
            XCTAssertNoThrow(try view(form).inspect().find(text: BuiltInHookText.test(.webhook, withSecret: true)))
            actions.result = .failed(reason: "the server answered HTTP 401, so this was not tried again")
            try control(A11yID.hookFormTestButton, form).button().tap()
            await waitFor { form.test != .running }
            XCTAssertEqual(
                try control(A11yID.hookFormTestResult, form).text().string(),
                "The server answered HTTP 401, so this was not tried again.",
            )
        }

        func testSaveAndCancel() throws {
            let form = form(.webhook)
            XCTAssertTrue(try control(A11yID.hookFormSaveButton, form).isDisabled())
            form.draft.destination.url = "https://a"
            try control(A11yID.hookFormSaveButton, form).button().tap()
            XCTAssertEqual(saves, 1)
            try control(A11yID.hookFormCancelButton, form).button().tap()
            XCTAssertEqual(closes, 1)
        }

        func testTheFormSaysThatItWaitsAndCanBeClosed() async throws {
            let hook = try await store.addWebhook(settings)
            let form = BuiltInHookForm(hook, settings: settings, actions: actions.actions)
            await waitFor { form.phase == .editing }
            form.draft.destination.secret = "new"
            store.keychain.askAboutEverything()
            let saving = form.save()
            await waitFor { [store] in store.keychain.waiting == 1 }

            XCTAssertTrue(shows(A11yID.hookFormWaiting, form))
            XCTAssertTrue(try control(A11yID.hookFormAddressField, form).isDisabled())
            let button = try control(A11yID.hookFormCancelButton, form)
            XCTAssertFalse(button.isDisabled())
            XCTAssertEqual(try button.button().labelView().text().string(), "Close")

            store.keychain.refuse(writes: true)
            store.keychain.answerEverything()
            _ = await saving?.value
            XCTAssertTrue(shows(A11yID.hookFormProblem, form))
            XCTAssertFalse(shows(A11yID.hookFormWaiting, form))
        }

        func testTheNotes() async throws {
            settings.addHook(at: "/hooks/obsidian.sh")
            try await settings.addBuiltInHook(.copyNotes(folder: "/a", transcript: false), events: ["notes.finished"])
            let form = form(.obsidian)
            XCTAssertTrue(shows(A11yID.hookFormOwnNote, form))
            XCTAssertFalse(shows(A11yID.hookFormSharedNote, form))
            actions.finding = .iCloudDrive
            form.draft.folder = "/a"
            await waitFor { form.folderFinding != nil }
            XCTAssertTrue(shows(A11yID.hookFormSharedNote, form))
            XCTAssertTrue(shows(A11yID.hookFormFolderNote, form))
        }

        func testAnOutdatedFormSaysSo() async throws {
            let hook = try await store.addWebhook(settings)
            let form = BuiltInHookForm(hook, settings: settings, actions: actions.actions)
            await waitFor { form.phase == .editing }
            XCTAssertFalse(shows(A11yID.hookFormOutdated, form))
            settings.removeBuiltInHook(hook.id)
            XCTAssertTrue(shows(A11yID.hookFormOutdated, form))
            XCTAssertTrue(try control(A11yID.hookFormSaveButton, form).isDisabled())
        }

        /// Two folders can differ in the middle of a long path alone.
        func testTheFolderIsShownWhole() throws {
            let form = form(.obsidian)
            form.draft.folder = "/Users/me/" + String(repeating: "Long name/", count: 20) + "Vault"
            let path = try control(A11yID.hookFormFolder, form)
            XCTAssertEqual(try path.text().string(), form.draft.folder)
            XCTAssertThrowsError(try path.lineLimit())
            XCTAssertTrue(try path.fixedSize().vertical)
        }

        func testNothingIsSaidAboutAnAddressThatIsStillBeingRead() async throws {
            let hook = try await store.addWebhook(settings)
            let form = BuiltInHookForm(hook, settings: settings, actions: actions.actions)
            XCTAssertEqual(form.phase, .reading)
            XCTAssertFalse(shows(A11yID.hookFormConsentAgain, form))
            await waitFor { form.phase == .editing }
        }

        func testAMissingAddressIsSaid() async throws {
            let hook = try await store.addWebhook(settings)
            store.keychain[store.account(hook)] = nil
            settings = store.reload()
            let form = BuiltInHookForm(hook, settings: settings, actions: actions.actions)
            await waitFor { form.phase == .editing }
            XCTAssertTrue(shows(A11yID.hookFormAddressMissing, form))
        }

        /// An address can be what lets somebody in, so it is in its own field alone.
        func testTheAddressIsInItsFieldOnly() throws {
            let form = form(.webhook)
            form.draft.destination = store.address
            let texts = try view(form).inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
            XCTAssertTrue(texts.contains { $0.contains("hooks.example.com") }, "test premise")
            XCTAssertFalse(texts.contains { $0.contains("T0K3N") || $0.contains("s3cret") })
        }
    }
#endif
