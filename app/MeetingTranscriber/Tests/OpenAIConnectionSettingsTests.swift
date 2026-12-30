@testable import Core
@testable import MeetingTranscriber
import ViewInspector
import XCTest

/// Wiring of the saved-connection controls in Settings → Meeting Notes → AI Provider; the
/// switching logic itself is pinned in `AppSettingsOpenAIConnectionsTests`.
@MainActor
final class OpenAIConnectionSettingsTests: XCTestCase {
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var settings: AppSettings!

    override func setUp() async throws {
        try await super.setUp()
        settings = try makeIsolatedSettings()
        settings.protocolProvider = .openAICompatible
    }

    override func tearDown() async throws {
        settings = nil
        try await super.tearDown()
    }

    func testPickerSelectsTheConnectionAndShowsItsKey() async throws {
        settings.openAIAPIKey = "sk-work"
        let work = settings.activeOpenAIConnectionID
        settings.addOpenAIConnection()
        settings.openAIAPIKey = "sk-local"
        let drafts = ProtocolAPIKeyDrafts(settings: settings)
        let view = MeetingNotesSettingsView(settings: settings, apiKeyDrafts: drafts)

        try view.inspect()
            .find(viewWithAccessibilityIdentifier: A11yID.openAIConnectionPicker)
            .find(ViewType.Picker.self)
            .select(value: UUID?.some(work))

        XCTAssertEqual(settings.activeOpenAIConnectionID, work)
        await drafts.openAI.reading?.value
        XCTAssertEqual(drafts.openAI.text, "sk-work")
    }

    func testSwitchingHandsATypedKeyToTheConnectionBeingLeft() async throws {
        let work = settings.activeOpenAIConnectionID
        settings.addOpenAIConnection()
        let local = settings.activeOpenAIConnectionID
        let drafts = ProtocolAPIKeyDrafts(settings: settings)
        await drafts.openAI.reading?.value
        drafts.openAI.text = "sk-typed-not-committed"
        let view = MeetingNotesSettingsView(settings: settings, apiKeyDrafts: drafts)

        try view.inspect()
            .find(viewWithAccessibilityIdentifier: A11yID.openAIConnectionPicker)
            .find(ViewType.Picker.self)
            .select(value: UUID?.some(work))

        XCTAssertEqual(settings.openAIAPIKey, "")
        settings.selectOpenAIConnection(local)
        XCTAssertEqual(settings.openAIAPIKey, "sk-typed-not-committed")
    }

    /// Controls with `prompts` and a switch that records it ran around the change.
    private func makeControls(_ prompts: OpenAIConnectionPrompts, switches: @escaping () -> Void = {}) -> OpenAIConnectionControls {
        OpenAIConnectionControls(settings: settings, prompts: prompts) { change in
            switches()
            change()
        }
    }

    func testAddButtonAsksForANameAndCreatesNothing() throws {
        let prompts = OpenAIConnectionPrompts()

        try makeControls(prompts).inspect()
            .find(viewWithAccessibilityIdentifier: A11yID.openAIConnectionAddButton)
            .find(ViewType.Button.self)
            .tap()

        XCTAssertTrue(prompts.isAdding)
        XCTAssertEqual(prompts.newName, "Connection 2")
        XCTAssertEqual(settings.openAIConnections.count, 1)
    }

    func testCreatingAddsTheNamedConnectionThroughTheSwitch() {
        let first = settings.activeOpenAIConnectionID
        let prompts = OpenAIConnectionPrompts()
        prompts.beginAdd(settings: settings)
        prompts.newName = "  Work Azure "
        var switched = 0

        makeControls(prompts) { switched += 1 }.confirmAdd()

        XCTAssertEqual(settings.activeOpenAIConnection?.name, "Work Azure")
        XCTAssertNotEqual(settings.activeOpenAIConnectionID, first)
        XCTAssertEqual(switched, 1, "the key draft must be handed over around the change")
        XCTAssertFalse(prompts.isAdding)
    }

    func testABlankNameCreatesNothing() {
        let prompts = OpenAIConnectionPrompts()
        prompts.beginAdd(settings: settings)
        prompts.newName = "   "

        XCTAssertFalse(prompts.canCreate)
        makeControls(prompts).confirmAdd()

        XCTAssertEqual(settings.openAIConnections.count, 1)
    }

    func testRenameButtonAsksForTheSelectedConnectionsNameAndRenamesNothing() throws {
        settings.renameActiveOpenAIConnection("Work")
        let selected = settings.activeOpenAIConnection
        let prompts = OpenAIConnectionPrompts()

        try makeControls(prompts).inspect()
            .find(viewWithAccessibilityIdentifier: A11yID.openAIConnectionRenameButton)
            .find(ViewType.Button.self)
            .tap()

        XCTAssertEqual(prompts.renaming, selected)
        XCTAssertEqual(prompts.renameName, "Work")
        XCTAssertEqual(settings.activeOpenAIConnection?.name, "Work")
    }

    func testRenamingAConnectionWithAClearedNameStartsEmpty() {
        settings.renameActiveOpenAIConnection("")
        let prompts = OpenAIConnectionPrompts()

        prompts.beginRename(settings: settings)

        XCTAssertEqual(prompts.renameName, "", "the picker's placeholder label must not become the name")
        XCTAssertFalse(prompts.canRename)
    }

    func testConfirmingRenameRenamesTheSelectedConnection() {
        let prompts = OpenAIConnectionPrompts()
        prompts.beginRename(settings: settings)
        prompts.renameName = "  Work Azure "

        makeControls(prompts).confirmRename()

        XCTAssertEqual(settings.activeOpenAIConnection?.name, "Work Azure")
        XCTAssertNil(prompts.renaming)
    }

    func testABlankRenameKeepsTheName() {
        settings.renameActiveOpenAIConnection("Work")
        let prompts = OpenAIConnectionPrompts()
        prompts.beginRename(settings: settings)
        prompts.renameName = "   "

        XCTAssertFalse(prompts.canRename)
        makeControls(prompts).confirmRename()

        XCTAssertEqual(settings.activeOpenAIConnection?.name, "Work")
    }

    func testConfirmingRenameDoesNothingOnceAnotherConnectionIsSelected() {
        let first = settings.activeOpenAIConnectionID
        settings.addOpenAIConnection(named: "Local")
        let prompts = OpenAIConnectionPrompts()
        prompts.beginRename(settings: settings)
        prompts.renameName = "Renamed"
        settings.selectOpenAIConnection(first)

        makeControls(prompts).confirmRename()

        XCTAssertFalse(settings.openAIConnections.map(\.name).contains("Renamed"))
    }

    func testDeleteButtonAsksAboutTheSelectedConnectionAndDeletesNothing() throws {
        settings.addOpenAIConnection()
        let selected = settings.activeOpenAIConnection
        let prompts = OpenAIConnectionPrompts()

        try makeControls(prompts).inspect()
            .find(viewWithAccessibilityIdentifier: A11yID.openAIConnectionDeleteButton)
            .find(ViewType.Button.self)
            .tap()

        XCTAssertEqual(prompts.deleting, selected)
        XCTAssertEqual(settings.openAIConnections.count, 2)
    }

    func testConfirmingDeleteDeletesTheSelectedConnectionThroughTheSwitch() {
        let first = settings.activeOpenAIConnectionID
        settings.addOpenAIConnection()
        let prompts = OpenAIConnectionPrompts()
        prompts.beginDelete(settings: settings)
        var switched = 0

        makeControls(prompts) { switched += 1 }.confirmDelete()

        XCTAssertEqual(settings.openAIConnections.map(\.id), [first])
        XCTAssertEqual(switched, 1, "the key draft must be handed over around the change")
        XCTAssertNil(prompts.deleting)
    }

    func testConfirmingDeleteDoesNothingOnceAnotherConnectionIsSelected() {
        let first = settings.activeOpenAIConnectionID
        settings.addOpenAIConnection()
        let prompts = OpenAIConnectionPrompts()
        prompts.beginDelete(settings: settings)
        settings.selectOpenAIConnection(first)

        makeControls(prompts).confirmDelete()

        XCTAssertEqual(settings.openAIConnections.count, 2)
    }

    func testDeleteButtonIsDisabledForTheLastConnection() throws {
        let button = try MeetingNotesSettingsView(settings: settings).inspect()
            .find(viewWithAccessibilityIdentifier: A11yID.openAIConnectionDeleteButton)
            .find(ViewType.Button.self)

        XCTAssertTrue(button.isDisabled())
    }
}
