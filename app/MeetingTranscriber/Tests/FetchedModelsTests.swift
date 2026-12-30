@testable import Core
@testable import MeetingTranscriber
import os
import ViewInspector
import XCTest

/// What the list of models a server returns does to the model that is set, and
/// which key it is asked for with.
@MainActor
final class FetchedModelsTests: XCTestCase {
    /// Answers for one made-up host only, since it is registered for the shared session.
    private final class ModelServer: URLProtocol {
        static let host = "models.invalid"
        /// The Authorization header of each request, "" without one.
        static let keys = OSAllocatedUnfairLock(initialState: [String]())

        override static func canInit(with request: URLRequest) -> Bool {
            request.url?.host() == host
        }

        override static func canonicalRequest(for request: URLRequest) -> URLRequest {
            request
        }

        override func startLoading() {
            let key = request.value(forHTTPHeaderField: "Authorization") ?? ""
            Self.keys.withLock { $0.append(key) }
            guard let url = request.url,
                  let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else { return }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Self.list(url))
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}

        /// The models are the first part of the path, separated by commas.
        private static func list(_ url: URL) -> Data {
            let models = url.pathComponents[1].split(separator: ",").map { #"{"id":"\#($0)"}"# }
            return Data(#"{"data":[\#(models.joined(separator: ","))]}"#.utf8)
        }
    }

    override func setUp() async throws {
        try await super.setUp()
        ModelServer.keys.withLock { $0 = [] }
        URLProtocol.registerClass(ModelServer.self)
    }

    override func tearDown() async throws {
        URLProtocol.unregisterClass(ModelServer.self)
        try await super.tearDown()
    }

    /// A list can leave out a model that works all the same, and looking at the
    /// pane is enough to fetch it.
    func testOnlyAModelNobodyChoseIsReplaced() async throws {
        let expected = [
            "my-model": "my-model", "model-b": "model-b",
            "": "model-a", "  ": "model-a", AppSettings.defaultOpenAIModel: "model-a",
        ]
        for (saved, model) in expected {
            let settings = try makeIsolatedSettings()
            settings.openAIEndpoint = "http://\(ModelServer.host)/model-a,model-b/v1"
            settings.openAIModel = saved
            await MeetingNotesSettingsView(settings: settings).fetchModels()
            XCTAssertEqual(settings.openAIModel, model, "saved: \"\(saved)\"")
        }
    }

    /// The list takes the place of the field, so what is in the field is settled
    /// then: an edit left behind would replace the model at the next commit.
    private func fetchModels(whileTyping field: OpenAIConnectionDrafts.Field, _ text: String) async throws
        -> (AppSettings, ProtocolAPIKeyDrafts) {
        let settings = try makeIsolatedSettings()
        settings.openAIEndpoint = "http://\(ModelServer.host)/model-a,model-b/v1"
        settings.openAIModel = "saved-model"
        let drafts = ProtocolAPIKeyDrafts(settings: settings)
        drafts.connection[field] = text
        await MeetingNotesSettingsView(settings: settings, apiKeyDrafts: drafts).fetchModels()
        return (settings, drafts)
    }

    func testAnEmptiedModelFieldDoesNotWipeTheModelTakenFromTheList() async throws {
        for typed in ["", "  ", AppSettings.defaultOpenAIModel] {
            let (settings, drafts) = try await fetchModels(whileTyping: \.openAIModel, typed)
            XCTAssertEqual(settings.openAIModel, "model-a", "typed: \"\(typed)\"")

            drafts.commitPending()

            XCTAssertEqual(settings.openAIModel, "model-a", "typed: \"\(typed)\"")
        }
    }

    func testAModelBeingTypedIsTakenWhenTheListArrives() async throws {
        let (settings, drafts) = try await fetchModels(whileTyping: \.openAIModel, "my-model")
        XCTAssertEqual(settings.openAIModel, "my-model")

        settings.openAIModel = "model-b" // chosen in the picker
        drafts.commitPending()

        XCTAssertEqual(settings.openAIModel, "model-b")
    }

    func testAnEndpointBeingTypedIsNotTakenWhenTheListArrives() async throws {
        let (settings, drafts) = try await fetchModels(whileTyping: \.openAIEndpoint, "http://gpu-b")

        XCTAssertEqual(settings.openAIEndpoint, "http://\(ModelServer.host)/model-a,model-b/v1")
        XCTAssertEqual(drafts.connection[\.openAIEndpoint], "http://gpu-b")
    }

    /// Ollama lists every model with its tag and takes a name without one for
    /// ":latest", so the default is there although the list does not have it.
    func testANameWithoutATagIsListedAsLatest() async throws {
        for (tag, model) in [("latest", AppSettings.defaultOpenAIModel), ("70b", "\(AppSettings.defaultOpenAIModel):70b")] {
            let settings = try makeIsolatedSettings()
            settings.openAIEndpoint = "http://\(ModelServer.host)/model-a,\(AppSettings.defaultOpenAIModel):\(tag)/v1"
            await MeetingNotesSettingsView(settings: settings).fetchModels()
            XCTAssertEqual(settings.openAIModel, model, tag)
        }
    }

    /// The selection cannot be read, and the only connection there is was not selected.
    func testNoServerIsAskedWhileTheSelectedConnectionCannotBeRead() async {
        let defaults = InMemoryDefaults()
        var settings = AppSettings(defaults: defaults, keychain: keychain.access)
        settings.openAIEndpoint = "http://\(ModelServer.host)/model-a/v1"
        settings.addOpenAIConnection()
        defaults.set("not-an-id", forKey: "activeOpenAIConnectionID")
        settings = AppSettings(defaults: defaults, keychain: keychain.access)

        await MeetingNotesSettingsView(settings: settings).fetchModels()

        XCTAssertEqual(ModelServer.keys.withLock(\.self), [])
    }

    /// Its entry can hold an address the user has not seen for long, so they get to
    /// see it before its key goes there. A healthy pane asks as it opens.
    func testAConnectionChosenForAnUnreadableOneIsNotAskedByItself() async throws {
        let defaults = InMemoryDefaults()
        var settings = AppSettings(defaults: defaults, keychain: keychain.access)
        settings.protocolProvider = .openAICompatible
        settings.openAIEndpoint = "http://\(ModelServer.host)/model-a/v1"
        func paneAppears(choosing id: UUID? = nil) throws {
            let drafts = ProtocolAPIKeyDrafts(settings: settings)
            let view = MeetingNotesSettingsView(settings: settings, apiKeyDrafts: drafts)
            if let id {
                try view.inspect().find(viewWithAccessibilityIdentifier: A11yID.openAIConnectionPicker)
                    .find(ViewType.Picker.self).select(value: UUID?.some(id))
            }
            _ = try view.inspect().find(ViewType.HStack.self) { try $0.callOnAppear(); return true }
        }
        try paneAppears()
        await waitFor(!ModelServer.keys.withLock(\.isEmpty), timeout: .seconds(5))
        XCTAssertEqual(ModelServer.keys.withLock(\.count), 1)

        ModelServer.keys.withLock { $0 = [] }
        defaults.set("not-an-id", forKey: "activeOpenAIConnectionID")
        settings = AppSettings(defaults: defaults, keychain: keychain.access)
        try paneAppears(choosing: settings.openAIConnections[0].id)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(ModelServer.keys.withLock(\.count), 0)

        // Another tab, and back: the pane is a new one.
        try paneAppears()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(ModelServer.keys.withLock(\.count), 0)
    }

    func testNoServerIsAskedAtAnAddressThatIsNoWebAddress() async throws {
        let settings = try makeIsolatedSettings(keychain: keychain)
        for endpoint in ["ftp://\(ModelServer.host)/model-a/v1", "https://[invalid", ""] {
            settings.openAIEndpoint = endpoint
            await MeetingNotesSettingsView(settings: settings).fetchModels()
        }
        XCTAssertEqual(ModelServer.keys.withLock(\.self), [])
        XCTAssertEqual(keychain.count(.read, settings.storedOpenAIKey.account), 0)
    }

    /// The key was read for the address the user asked about.
    func testNoServerIsAskedOnceTheAddressChangedDuringTheKeyQuestion() async throws {
        let settings = try makeIsolatedSettings(keychain: keychain)
        settings.openAIEndpoint = "http://\(ModelServer.host)/model-a/v1"
        let account = settings.storedOpenAIKey.account
        keychain[account] = "sk-a"
        keychain.ask(about: account)
        addTeardownBlock { [keychain] in keychain.answer(about: account) }
        let fetch = Task { await MeetingNotesSettingsView(settings: settings).fetchModels() }
        await waitFor(self.keychain.waiting == 1)

        settings.openAIEndpoint = "http://\(ModelServer.host)/model-b/v1"
        keychain.answer(about: account)
        await fetch.value

        XCTAssertEqual(ModelServer.keys.withLock(\.self), [])
    }

    // MARK: - The key

    private let keychain = StandInKeychain()

    /// The pane after macOS refused the saved key, with the list it fetches as it opens.
    private func paneWithARefusedKey() async throws -> (MeetingNotesSettingsView, APIKeyDraft, account: String) {
        let settings = try makeIsolatedSettings(keychain: keychain)
        settings.protocolProvider = .openAICompatible
        settings.openAIEndpoint = "http://\(ModelServer.host)/model-a/v1"
        let account = settings.storedOpenAIKey.account
        keychain[account] = "sk-saved"
        keychain.refuse(reads: true)
        let drafts = ProtocolAPIKeyDrafts(settings: settings)
        let view = MeetingNotesSettingsView(settings: settings, apiKeyDrafts: drafts)
        await drafts.openAI.reading?.value
        await view.fetchModels()
        XCTAssertEqual(ModelServer.keys.withLock(\.self), [], "asked without the key")
        XCTAssertEqual(keychain.count(.read, account), 1, "macOS asks once more about a key just refused")
        keychain.refuse()
        return (view, drafts.openAI, account)
    }

    /// An entry of another program stays one macOS asks about, also after the key
    /// in it was replaced here.
    func testAKeyJustEnteredIsNotReadBackForTheList() async throws {
        let (view, key, account) = try await paneWithARefusedKey()
        key.text = "sk-new"
        key.commit()
        await waitFor(self.keychain[account] == "sk-new", timeout: .seconds(5))
        keychain.ask(about: account)
        addTeardownBlock { [keychain] in keychain.answer(about: account) }
        let fetch = Task { await view.fetchModels() }
        await waitFor(!ModelServer.keys.withLock(\.isEmpty), timeout: .seconds(5))
        XCTAssertEqual(ModelServer.keys.withLock(\.self), ["Bearer sk-new"])
        XCTAssertEqual(keychain.count(.read, account), 1)
        keychain.answer(about: account)
        await fetch.value
    }

    /// The only way back to a refused key without leaving the pane.
    func testRefreshAsksAgainForARefusedKey() async throws {
        let (view, key, account) = try await paneWithARefusedKey()
        try view.inspect().find(viewWithAccessibilityIdentifier: A11yID.openAIRefreshModelsButton).button().tap()
        await waitFor(!ModelServer.keys.withLock(\.isEmpty), timeout: .seconds(5))
        XCTAssertEqual(ModelServer.keys.withLock(\.self), ["Bearer sk-saved"])
        await waitFor(key.text == "sk-saved", timeout: .seconds(5))
        XCTAssertEqual(key.text, "sk-saved", "the field has it too")
        XCTAssertNil(key.notice)
        XCTAssertEqual(keychain.count(.read, account), 2)
    }

    func testRefreshUsesAKeyStillBeingTyped() async throws {
        let (view, key, account) = try await paneWithARefusedKey()
        key.text = "sk-typed"
        try view.inspect().find(viewWithAccessibilityIdentifier: A11yID.openAIRefreshModelsButton).button().tap()
        await waitFor(!ModelServer.keys.withLock(\.isEmpty), timeout: .seconds(5))
        XCTAssertEqual(ModelServer.keys.withLock(\.self), ["Bearer sk-typed"])
        XCTAssertEqual(keychain.count(.read, account), 1, "macOS asks about the key being replaced")
    }
}
