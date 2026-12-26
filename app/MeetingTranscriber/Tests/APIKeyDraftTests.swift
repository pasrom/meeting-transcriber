import AppKit
@testable import Core
@testable import MeetingTranscriber
import SwiftUI
import ViewInspector
import XCTest

/// An API key field while its saved key is on the way, or cannot be had.
@MainActor
final class APIKeyDraftTests: XCTestCase {
    private let keychain = StandInKeychain()
    private lazy var store = APIKeyStore(keychain: keychain.access)

    private func key(_ account: String) -> StoredAPIKey {
        StoredAPIKey(account: account, store: store)
    }

    /// A draft of the key "a", which macOS is asking about.
    private func draftWhileAsked(saved: String? = "sk-saved") async -> APIKeyDraft {
        keychain["a"] = saved
        keychain.ask(about: "a")
        addTeardownBlock { [keychain] in keychain.answer(about: "a") }
        let draft = APIKeyDraft(key("a"))
        await waitFor(self.keychain.count(.read, "a") == 1, timeout: .seconds(5))
        XCTAssertEqual(keychain.count(.read, "a"), 1)
        return draft
    }

    private func answer(_ draft: APIKeyDraft) async {
        keychain.answer(about: "a")
        await draft.reading?.value
    }

    // MARK: - The read is on its way

    func testTheSavedKeyIsFilledInOnceItArrives() async {
        let draft = await draftWhileAsked()
        XCTAssertEqual(draft.state, .reading)
        XCTAssertEqual(draft.text, "")
        await answer(draft)
        XCTAssertEqual(draft.state, .known)
        XCTAssertEqual(draft.text, "sk-saved")
        XCTAssertFalse(draft.isEdited)
    }

    func testAKeyBeingTypedWinsOverTheLateAnswer() async {
        let draft = await draftWhileAsked()
        draft.text = "sk-typed"
        await answer(draft)
        XCTAssertEqual(draft.text, "sk-typed")
        XCTAssertEqual(keychain["a"], "sk-saved", "not committed yet")
        draft.commit()
        store.finishSaves()
        XCTAssertEqual(keychain["a"], "sk-typed")
    }

    func testAKeyCommittedBeforeTheAnswerStays() async {
        let draft = await draftWhileAsked()
        draft.text = "sk-typed"
        draft.commit()
        await answer(draft)
        store.finishSaves()
        XCTAssertEqual(draft.text, "sk-typed")
        XCTAssertEqual(draft.saved, "sk-typed")
        XCTAssertEqual(keychain["a"], "sk-typed")
    }

    func testAFieldLeftEmptyBeforeTheAnswerDeletesNothing() async {
        let draft = await draftWhileAsked()
        draft.commit()
        draft.text = "x"
        draft.text = ""
        draft.commit()
        await answer(draft)
        store.finishSaves()
        XCTAssertEqual(draft.text, "sk-saved")
        XCTAssertEqual(keychain.count(.write, "a"), 0)
    }

    /// The key arrived under the typed one, so nobody saw that there is one.
    func testEmptyingTheFieldAgainBringsUpAKeyNeverShown() async {
        let draft = await draftWhileAsked()
        draft.text = "x"
        await answer(draft)
        XCTAssertEqual(draft.saved, "sk-saved")
        draft.text = ""
        XCTAssertFalse(draft.commit())
        XCTAssertEqual(draft.text, "sk-saved")
        XCTAssertEqual(keychain.count(.write, "a"), 0)

        draft.text = ""
        XCTAssertTrue(draft.commit(), "now it was shown, so this deletes it")
        store.finishSaves()
        XCTAssertNil(keychain["a"])
    }

    func testTypingTheSavedKeyItselfCountsAsHavingSeenIt() async {
        let draft = await draftWhileAsked()
        draft.text = "sk-saved"
        await answer(draft)
        draft.text = ""
        XCTAssertTrue(draft.commit())
        store.finishSaves()
        XCTAssertNil(keychain["a"])
    }

    // MARK: - No answer, or a refusal

    func testARefusedReadIsSaidAndDeletesNothing() async {
        keychain["a"] = "sk-saved"
        keychain.refuse(reads: true)
        let draft = APIKeyDraft(key("a"))
        await draft.reading?.value
        XCTAssertEqual(draft.state, .unreadable)
        XCTAssertNotNil(draft.notice)
        XCTAssertFalse(draft.commit())
        XCTAssertEqual(keychain.count(.write, "a"), 0)

        draft.text = "sk-new"
        draft.commit()
        store.finishSaves()
        XCTAssertNil(draft.notice)
        XCTAssertEqual(keychain["a"], "sk-new")
    }

    func testNoSavedKeyIsNoRefusal() async {
        let draft = APIKeyDraft(key("a"))
        await draft.reading?.value
        XCTAssertEqual(draft.state, .known)
        XCTAssertNil(draft.notice)
    }

    func testAKeyThatCouldNotBeSavedIsNotShownAsSaved() async {
        keychain["a"] = "sk-saved"
        let draft = APIKeyDraft(key("a"))
        await draft.reading?.value
        keychain.refuse(writes: true)
        draft.text = "sk-new"
        draft.commit()
        await waitFor(draft.state == .notSaved, timeout: .seconds(5))
        XCTAssertEqual(draft.state, .notSaved)
        XCTAssertNotNil(draft.notice)
        await draft.reading?.value
        XCTAssertEqual(draft.state, .notSaved)
        XCTAssertEqual(draft.saved, "sk-saved", "still the key in use")
        XCTAssertEqual(draft.text, "sk-new")

        keychain.refuse()
        XCTAssertTrue(draft.commit(), "the next commit tries again")
        store.finishSaves()
        XCTAssertEqual(keychain["a"], "sk-new")
        XCTAssertNil(draft.notice)
    }

    func testAKeyThatCouldNotBeDeletedIsShownAgain() async {
        keychain["a"] = "sk-saved"
        let draft = APIKeyDraft(key("a"))
        await draft.reading?.value
        keychain.refuse(writes: true)
        draft.text = ""
        draft.commit()
        await waitFor(draft.state == .notSaved, timeout: .seconds(5))
        await draft.reading?.value
        XCTAssertEqual(draft.text, "sk-saved")
        XCTAssertNotNil(draft.notice)
    }

    // MARK: - Several keys, several readers

    func testAnAnswerForTheConnectionLeftDoesNotReachTheOneShown() async {
        keychain["b"] = "sk-b"
        let draft = await draftWhileAsked()
        let first = draft.reading
        draft.show(key("b"))
        await draft.reading?.value
        XCTAssertEqual(draft.text, "sk-b")
        keychain.answer(about: "a")
        await first?.value
        XCTAssertEqual(draft.text, "sk-b")
        XCTAssertEqual(draft.saved, "sk-b")
    }

    func testMacOSAsksOnceHoweverManyWantTheKey() async {
        let draft = await draftWhileAsked()
        let modelList = Task { [key = key("a")] in await key.read() }
        draft.show(key("b"))
        draft.show(key("a"))
        await letTasksStart()
        await answer(draft)
        let answered = await modelList.value
        XCTAssertEqual(answered, .found("sk-saved"))
        XCTAssertEqual(draft.text, "sk-saved")
        XCTAssertEqual(keychain.count(.read, "a"), 1)

        _ = await key("a").read()
        XCTAssertEqual(keychain.count(.read, "a"), 2, "a key is not kept in memory")
    }

    /// The read never comes back here, as while nobody answers macOS.
    func testAKeySavedMeanwhileReleasesAReaderStillWaiting() async {
        _ = await draftWhileAsked()
        var answered: KeychainReading?
        Task { [key = key("a")] in answered = await key.read() }
        await letTasksStart()
        key("a").save("sk-new")
        XCTAssertEqual(key("a").blockingValue, "sk-new", "handed over counts, also before it is written")
        await waitFor(answered != nil, timeout: .seconds(5))
        XCTAssertEqual(answered, .found("sk-new"))
        XCTAssertEqual(keychain["a"], "sk-saved", "not written yet")
    }

    func testAQuestionAboutOneKeyDoesNotHoldUpAnother() async {
        keychain.ask(about: "a")
        addTeardownBlock { [keychain] in keychain.answer(about: "a") }
        key("a").save("sk-a")
        key("b").save("sk-b")
        await waitFor(self.keychain["b"] != nil, timeout: .seconds(5))
        XCTAssertEqual(keychain["b"], "sk-b")
        XCTAssertNil(keychain["a"])
    }

    // MARK: - A save that fails after the field is gone

    func testAFailedSaveIsSaidOnComingBackToTheConnection() async {
        keychain["a"] = "sk-saved"
        keychain["b"] = "sk-b"
        keychain.refuse(writes: true)
        let draft = APIKeyDraft(key("a"))
        await draft.reading?.value
        draft.text = "sk-new"
        draft.commit()
        draft.show(key("b"))
        store.finishSaves()
        await draft.reading?.value
        XCTAssertNil(draft.notice, "this one was not changed")

        draft.show(key("a"))
        await draft.reading?.value
        XCTAssertEqual(draft.state, .notSaved)
        XCTAssertEqual(draft.text, "sk-saved")

        keychain.refuse()
        draft.text = "sk-new"
        draft.commit()
        store.finishSaves()
        draft.show(key("a"))
        await draft.reading?.value
        XCTAssertNil(draft.notice, "saved now")
    }

    /// The pane is opened again while macOS is still asking about the key.
    func testAFieldOpenedDuringASaveSaysWhenItFails() async {
        keychain["a"] = "sk-saved"
        keychain.refuse(writes: true)
        keychain.ask(about: "a")
        key("a").save("sk-new")
        var announced: [String] = []
        let draft = APIKeyDraft(key("a")) { announced.append($0) }
        await draft.reading?.value
        XCTAssertEqual(draft.text, "sk-new")
        XCTAssertNil(draft.notice)
        keychain.answer(about: "a")
        await waitFor(draft.state == .notSaved, timeout: .seconds(5))
        await draft.reading?.value
        XCTAssertEqual(draft.saved, "sk-saved")
        XCTAssertEqual(draft.text, "sk-new", "stays for another try")
        XCTAssertEqual(announced, [draft.notice])
    }

    func testOfTwoSavesTheLaterOneStays() async {
        keychain.ask(about: "a")
        key("a").save("sk-1")
        key("a").save("")
        let exists = await key("a").exists()
        XCTAssertFalse(exists)
        keychain.answer(about: "a")
        store.finishSaves()
        XCTAssertNil(keychain["a"])
        XCTAssertEqual(keychain.count(.write, "a"), 2)
    }

    /// The main actor runs its tasks in the order they were made, and a read
    /// joins the wait before it gives the actor back, so all made so far do.
    private func letTasksStart() async {
        await Task {}.value
    }

    // MARK: - Others who need the key

    func testWhoWaitsForTheKeyGetsTheOneShownLast() async {
        let draft = await draftWhileAsked()
        keychain["b"] = "sk-b"
        keychain.ask(about: "b")
        addTeardownBlock { [keychain] in keychain.answer(about: "b") }
        let first = draft.reading
        let waiting = Task { await draft.savedKey() }
        await letTasksStart()
        draft.show(key("b"))
        keychain.answer(about: "a")
        await first?.value
        await letTasksStart()
        keychain.answer(about: "b")
        let answer = await waiting.value
        XCTAssertEqual(answer, .found("sk-b"))
    }

    func testOnlyARefusedReadIsRetried() async {
        keychain["a"] = "sk-saved"
        let draft = APIKeyDraft(key("a"))
        await draft.reading?.value
        draft.retryRefusedRead()
        await draft.reading?.value
        XCTAssertEqual(keychain.count(.read, "a"), 1)
    }

    // MARK: - The field

    func testTheFieldKeepsWhatIsBeingTypedWhenTheSavedKeyArrives() throws {
        let draft = Binding<String>(wrappedValue: "sk-typed")
        let field = DraftTextField("", value: "", draft: draft, secure: true) { _ in }
        try field.inspect().find(ViewType.SecureField.self).callOnAppear()
        XCTAssertEqual(draft.wrappedValue, "sk-typed")
        try field.inspect().find(ViewType.SecureField.self).callOnChange(oldValue: "", newValue: "sk-saved")
        XCTAssertEqual(draft.wrappedValue, "sk-typed")
    }

    func testTheRowSaysThatTheKeyCouldNotBeRead() async throws {
        keychain.refuse(reads: true)
        let draft = APIKeyDraft(key("a"))
        let row = APIKeyRow(setting: .openAIAPIKey, identifier: A11yID.openAIAPIKeyField, key: draft)
        XCTAssertThrowsError(try row.inspect().find(viewWithAccessibilityIdentifier: A11yID.apiKeyNotice))
        await draft.reading?.value
        XCTAssertNoThrow(try row.inspect().find(viewWithAccessibilityIdentifier: A11yID.apiKeyNotice))
        let field = try row.inspect().find(DraftTextField.self)
        XCTAssertEqual(try field.accessibilityHint().string(), draft.notice)
    }

    // MARK: - Notion

    func testAnUnreadableTokenIsNotCalledMissing() async throws {
        keychain.refuse(reads: true)
        let settings = try makeIsolatedSettings(keychain: keychain)
        settings.notionExportEnabled = true
        settings.notionDatabaseID = StubNotionSettingsClient.databaseID
        let model = NotionExportSettingsModel(settings: settings) { _ in StubNotionSettingsClient() }
        await model.start()
        XCTAssertNil(model.configurationNotice)
        XCTAssertFalse(model.canExport)
        XCTAssertFalse(model.isNotionConnected)
        let view = NotionExportSettingsView(settings: settings, model: model)
        XCTAssertNoThrow(try view.inspect().find(viewWithAccessibilityIdentifier: A11yID.apiKeyNotice))
    }

    /// Once the token is there Notion is asked, but not with one half typed.
    func testNotionIsAskedWithTheSavedTokenOnly() async throws {
        for typed in ["", "ntn_half"] {
            let settings = try makeIsolatedSettings(keychain: keychain)
            settings.notionExportEnabled = true
            settings.notionDatabaseID = StubNotionSettingsClient.databaseID
            settings.notionAPIKey = "ntn_saved"
            let client = StubNotionSettingsClient()
            var tokens: [String] = []
            let model = NotionExportSettingsModel(settings: settings) { token in
                tokens.append(token)
                return client
            }
            model.apiKey.text = typed
            await model.start()
            await model.refreshAfterActivation()
            XCTAssertTrue(model.isNotionConnected)
            XCTAssertEqual(Set(tokens), typed.isEmpty ? ["ntn_saved"] : [])
            XCTAssertEqual(settings.notionAPIKey, "ntn_saved")
        }
    }

    // MARK: - Quit

    func testAQuitWaitsForAKeyJustHandedOver() throws {
        let settings = try makeIsolatedSettings(keychain: keychain)
        let state = try AppState(
            pipelineEnvironment: makeIsolatedPipelineEnvironment(), settings: settings, notifier: SilentNotifier(),
        )
        let key = settings.storedOpenAIKey
        keychain.ask(about: key.account)
        key.save("sk-last")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { [keychain] in keychain.answer(about: key.account) }
        state.tearDownBeforeExit()
        XCTAssertEqual(keychain[key.account], "sk-last")
    }

    /// Asked twice, as by the app and an open pane, it has one budget, and what
    /// the first leaves is there for a key handed over in between.
    func testAQuitHasOneBudgetForAllItsWaits() {
        let store = APIKeyStore(keychain: keychain.access, quitBudget: 2)
        keychain.ask(about: "a")
        addTeardownBlock { [keychain] in keychain.answer(about: "a") }
        store.save("sk-a", "a")
        let start = ContinuousClock.now
        store.finishSavesBeforeQuit(reserve: 1)
        let first = ContinuousClock.now - start
        XCTAssertLessThan(first, .milliseconds(1900))
        store.save("sk-b", "b")
        store.finishSavesBeforeQuit(reserve: 0)
        XCTAssertEqual(keychain["b"], "sk-b")
        store.finishSavesBeforeQuit(reserve: 0)
        XCTAssertLessThan(ContinuousClock.now - start, .milliseconds(3500))
        XCTAssertNil(keychain["a"])
    }

    /// Asked of the panes: `tearDownBeforeExit` comes before the notification.
    func testAKeyStillInTheFieldIsSavedWhenTheAppQuits() async throws {
        let settings = try makeIsolatedSettings(keychain: keychain)
        settings.notionExportEnabled = true
        settings.protocolProvider = .openAICompatible
        settings.openAIEndpoint = "http://127.0.0.1:9/v1"
        let drafts = ProtocolAPIKeyDrafts(settings: settings)
        let model = NotionExportSettingsModel(settings: settings) { _ in StubNotionSettingsClient() }
        await drafts.openAI.reading?.value
        await model.apiKey.reading?.value
        let notes = MeetingNotesSettingsView(settings: settings, apiKeyDrafts: drafts)
        let notion = Form { NotionExportSettingsView(settings: settings, model: model) }
        for (view, draft, key) in [
            (AnyView(notes), drafts.openAI, settings.storedOpenAIKey), (AnyView(notion), model.apiKey, settings.storedNotionKey),
        ] {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 660, height: 900), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: view)
            pump { window.contentView?.descendants(of: NSSecureTextField.self).isEmpty == false }
            draft.text = "sk-last"
            keychain.ask(about: key.account)
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { [keychain] in keychain.answer(about: key.account) }
            NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: nil)
            XCTAssertEqual(keychain[key.account], "sk-last")
            window.contentView = NSView()
            window.close()
        }
    }

    func testSwitchingTheExportOnAsksNotionOnceTheTokenIsRead() async throws {
        let settings = try makeIsolatedSettings(keychain: keychain)
        settings.notionExportEnabled = true
        settings.notionAPIKey = "ntn_saved"
        let client = StubNotionSettingsClient()
        let model = NotionExportSettingsModel(settings: settings) { _ in client }
        await model.refreshAfterEnabling()
        XCTAssertEqual(client.databaseRequests, 1)
    }
}
