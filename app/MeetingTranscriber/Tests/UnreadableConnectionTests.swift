@testable import Core
import Foundation
@testable import MeetingTranscriber
@testable import ProtocolGen
@testable import SpeechProcessing
import ViewInspector
import XCTest

/// Which server the user selected cannot be told from what is stored: after a
/// downgrade, or with damaged preferences. Transcripts and keys then go nowhere
/// until the user selects or adds a connection, and what is stored stays.
@MainActor
final class UnreadableConnectionTests: XCTestCase {
    private var defaults = InMemoryDefaults()
    private let keychain = StandInKeychain()
    private let note = "The selected connection cannot be read. No meeting notes are made until you select or add one."
    private let keys = [
        "openAIConnections", "activeOpenAIConnectionID", "openAIEndpoint", "openAIModel", "openAIAPIKeyPlacement",
    ]

    private func makeSettings() -> AppSettings {
        AppSettings(defaults: defaults, apiKeyAccount: "unreadable-connection", keychain: keychain.access)
    }

    /// Two connections with a key each, Work and the selected Local.
    private func storeTwoConnections() {
        defaults = InMemoryDefaults()
        let settings = makeSettings()
        settings.protocolProvider = .openAICompatible
        settings.renameActiveOpenAIConnection("Work")
        settings.openAIEndpoint = "https://work.example/v1"
        settings.openAIAPIKey = "sk-work"
        settings.addOpenAIConnection(named: "Local")
        settings.openAIEndpoint = "http://gpu.example/v1"
        settings.openAIAPIKey = "sk-local"
    }

    private func editStoredList(_ edit: (inout [[String: Any]]) -> Void) throws {
        let data = try XCTUnwrap(defaults.data(forKey: "openAIConnections"))
        var list = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        edit(&list)
        try defaults.set(JSONSerialization.data(withJSONObject: list), forKey: "openAIConnections")
    }

    private func storedValues() -> [String: AnyHashable] {
        defaults.stored.filter { keys.contains($0.key) }.compactMapValues { $0 as? AnyHashable }
    }

    /// Every way the selected connection can fail to be established.
    private func damages() -> [(String, () throws -> Void)] {
        [
            ("selected entry unreadable", { try self.editStoredList { $0[1]["apiKeyPlacement"] = "queryParameter" } }),
            ("its ID malformed", { try self.editStoredList { $0[1]["id"] = "not-an-id" } }),
            ("selection malformed", { self.defaults.set("not-an-id", forKey: "activeOpenAIConnectionID") }),
            ("selection matches nothing", { self.defaults.set(UUID().uuidString, forKey: "activeOpenAIConnectionID") }),
            ("no selection", { self.defaults.removeObject(forKey: "activeOpenAIConnectionID") }),
            ("no list", { self.defaults.set(Data(#"{"not":"a list"}"#.utf8), forKey: "openAIConnections") }),
            ("list of the wrong type", { self.defaults.set("not data", forKey: "openAIConnections") }),
            ("empty list", { try self.editStoredList { $0 = [] } }),
            ("endpoint of the wrong type", { self.defaults.set(["http://gpu.example/v1"], forKey: "openAIEndpoint") }),
            ("endpoint gone", { self.defaults.removeObject(forKey: "openAIEndpoint") }),
            ("list gone", { self.defaults.removeObject(forKey: "openAIConnections") }),
            ("endpoint of the wrong type before connections", {
                self.defaults.removeObject(forKey: "openAIConnections")
                self.defaults.removeObject(forKey: "activeOpenAIConnectionID")
                self.defaults.set(1, forKey: "openAIEndpoint")
            }),
        ]
    }

    func testNothingIsSentAndNothingStoredIsReplaced() throws {
        for (name, damage) in damages() {
            storeTwoConnections()
            try damage()
            let before = storedValues()

            let settings = makeSettings()
            let pipeline = try PipelineController(
                settings: settings, notifier: SilentNotifier(), queueEnvironment: makeIsolatedPipelineEnvironment(),
            )

            XCTAssertTrue(pipeline.makeProtocolGenerator() is UnavailableProviderGenerator, name)
            XCTAssertEqual(settings.openAIAPIKey, "", "\(name): the key of another connection")
            XCTAssertEqual(storedValues(), before, name)
        }
    }

    func testThePaneSaysSoAndOffersNothingToSendWith() throws {
        for (name, damage) in damages() {
            storeTwoConnections()
            try damage()
            let pane = try MeetingNotesSettingsView(settings: makeSettings()).inspect()
            XCTAssertNoThrow(try pane.find(text: note), name)
            XCTAssertNoThrow(try pane.find(viewWithAccessibilityIdentifier: A11yID.openAIConnectionPicker).find(text: "Not Available"), name)
            for id in [
                A11yID.openAIEndpointField, A11yID.openAIAPIKeyField, A11yID.openAIRefreshModelsButton, A11yID.transcriptDestinationNote,
            ] {
                XCTAssertThrowsError(try pane.find(viewWithAccessibilityIdentifier: id), "\(name): \(id)")
            }
            for id in [A11yID.openAIConnectionDeleteButton, A11yID.openAIConnectionRenameButton] {
                XCTAssertTrue(try pane.find(viewWithAccessibilityIdentifier: id).button().isDisabled(), "\(name): \(id)")
            }
        }
    }

    /// Also when it is the one that was selected, whose endpoint could not be read.
    func testSelectingAConnectionLoadsItsServerAndKey() throws {
        for (index, endpoint, key) in [(0, "https://work.example/v1", "sk-work"), (1, "http://gpu.example/v1", "sk-local")] {
            storeTwoConnections()
            defaults.set(1, forKey: "openAIEndpoint")
            let settings = makeSettings()
            let view = MeetingNotesSettingsView(settings: settings)

            try view.inspect().find(viewWithAccessibilityIdentifier: A11yID.openAIConnectionPicker)
                .find(ViewType.Picker.self).select(value: UUID?.some(settings.openAIConnections[index].id))

            XCTAssertEqual(settings.openAIEndpoint, endpoint)
            XCTAssertEqual(settings.openAIAPIKey, key)
            XCTAssertEqual(settings.activeOpenAIConnection?.id, settings.openAIConnections[index].id)
            XCTAssertEqual(makeSettings().activeOpenAIConnection?.id, settings.activeOpenAIConnectionID, "after a relaunch")
            XCTAssertThrowsError(try view.inspect().find(text: note))
            XCTAssertNoThrow(try view.inspect().find(viewWithAccessibilityIdentifier: A11yID.openAIEndpointField))
        }
    }

    /// Earlier versions wrote the entry of the selected connection only when another
    /// was selected, so it can still have the server it was copied from.
    func testAHealthyLaunchBringsAnOldEntryUpToDate() throws {
        storeTwoConnections()
        try editStoredList { $0[1]["endpoint"] = "https://work.example/v1" }
        _ = makeSettings()
        defaults.set("not-an-id", forKey: "activeOpenAIConnectionID")

        let settings = makeSettings()
        settings.selectOpenAIConnection(settings.openAIConnections[1].id)

        XCTAssertEqual(settings.openAIEndpoint, "http://gpu.example/v1")
        XCTAssertEqual(settings.openAIAPIKey, "sk-local")
    }

    /// The entry may be the only good copy left.
    func testALaunchDoesNotWriteADamagedValueIntoTheEntry() {
        let damaged: [(String, Any)] = [
            ("openAIEndpoint", "https://[invalid"), ("openAIModel", 1), ("openAITemperature", "warm"), ("openAITopP", "most"),
            ("openAIAPIKeyPlacement", 1), ("openAIAPIKeyPlacement", "queryParameter"), ("openAIAPIKeyHeaderName", 1),
        ]
        for (key, value) in damaged {
            storeTwoConnections()
            let settings = makeSettings()
            settings.openAIModel = "model-b"
            settings.openAITemperature = 0.3
            settings.openAITopP = 0.6
            settings.openAIAPIKeyPlacement = .customHeader
            settings.openAIAPIKeyHeaderName = "x-key"
            defaults.set(value, forKey: key)
            let before = defaults.data(forKey: "openAIConnections")

            XCTAssertEqual(makeSettings().activeOpenAIConnection?.name, "Local", key)
            XCTAssertEqual(defaults.data(forKey: "openAIConnections"), before, "\(key): \(value)")
        }
    }

    func testEveryChangeIsWrittenIntoTheEntry() {
        func check<Value: Equatable>(
            _ live: ReferenceWritableKeyPath<AppSettings, Value>, _ value: Value, _ entry: KeyPath<OpenAIConnection, Value>,
        ) {
            storeTwoConnections()
            let settings = makeSettings()
            settings[keyPath: live] = value
            XCTAssertEqual(settings.activeOpenAIConnection?[keyPath: entry], value, "\(live)")
        }
        check(\.openAIEndpoint, "http://gpu.example/v2", \.endpoint)
        check(\.openAIModel, "model-b", \.model)
        check(\.openAITemperature, 0.3, \.temperature)
        check(\.openAITopP, 0.6, \.topP)
        check(\.openAIAPIKeyPlacement, .customHeader, \.apiKeyPlacement)
        check(\.openAIAPIKeyHeaderName, "x-key", \.apiKeyHeaderName)
    }

    /// Nothing is stored for the endpoint then, and that is no damage.
    func testTheDefaultServerStaysSelected() {
        _ = makeSettings()
        XCTAssertNil(defaults.object(forKey: "openAIEndpoint"))
        let settings = makeSettings()
        XCTAssertEqual(settings.activeOpenAIConnection?.name, "Default")
        XCTAssertEqual(settings.openAIEndpoint, AppSettings.defaultOpenAIEndpoint)
    }

    /// The app can end between any two writes.
    func testAnInterruptedChangeNeverPairsAKeyWithAnotherServer() {
        storeTwoConnections()
        let recorder = WriteRecorder()
        for (key, value) in defaults.stored {
            recorder.set(value, forKey: key)
        }
        recorder.states = []
        defaults = recorder
        let settings = makeSettings()
        let ids = settings.openAIConnections.map(\.id)
        settings.selectOpenAIConnection(ids[0])
        settings.selectOpenAIConnection(ids[1])
        settings.openAIEndpoint = "http://gpu.example/v2"
        settings.openAIModel = "model-b"
        settings.addOpenAIConnection(named: "New")
        settings.openAIEndpoint = "https://new.example/v1"
        settings.openAIAPIKey = "sk-new"
        settings.selectOpenAIConnection(ids[1])

        let hosts = ["sk-work": "work.example", "sk-local": "gpu.example"]
        for (index, stored) in recorder.states.enumerated() {
            defaults = InMemoryDefaults()
            for (key, value) in stored {
                defaults.set(value, forKey: key)
            }
            let settings = makeSettings()
            if let host = hosts[settings.openAIAPIKey] {
                XCTAssertEqual(URL(string: settings.openAIEndpoint)?.host(), host, "after write \(index)")
            }
        }
        XCTAssertGreaterThan(recorder.states.count, 20)
    }

    /// Adding writes the list, which loses what could not be read.
    func testAddingAConnectionStartsWithoutAKeyAndKeepsTheOriginalList() {
        for list in [Data(#"{"not":"a list"}"#.utf8), "not data"] as [AnyHashable] {
            storeTwoConnections()
            defaults.set(list.base, forKey: "openAIConnections")
            let settings = makeSettings()

            settings.addOpenAIConnection(named: "New")

            XCTAssertEqual(settings.openAIConnections.map(\.name), ["New"])
            XCTAssertEqual(settings.activeOpenAIConnection?.name, "New")
            XCTAssertEqual(settings.openAIAPIKey, "")
            XCTAssertEqual(defaults.object(forKey: "openAIConnectionsUnreadable") as? AnyHashable, list)
        }
    }

    func testAnAddedConnectionStaysSelectedAfterARelaunch() {
        storeTwoConnections()
        defaults.set(1, forKey: "openAIEndpoint")
        makeSettings().addOpenAIConnection(named: "New")

        XCTAssertEqual(makeSettings().activeOpenAIConnection?.name, "New")
    }
}

/// Keeps what was stored after each write.
private final class WriteRecorder: InMemoryDefaults {
    var states: [[String: Any]] = []

    override func set(_ value: Any?, forKey defaultName: String) {
        super.set(value, forKey: defaultName)
        states.append(stored)
    }
}
