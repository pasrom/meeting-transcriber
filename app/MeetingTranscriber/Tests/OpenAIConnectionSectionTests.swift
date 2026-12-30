import AppKit
@testable import Core
@testable import MeetingTranscriber
@testable import SpeechProcessing
import SwiftUI
import ViewInspector
import XCTest

/// Write-back of the Connection Settings fields, each driven through the view
/// so a wrong binding fails.
@MainActor
final class OpenAIConnectionSectionTests: XCTestCase {
    func testTheHelpNamesTheGroupAsItIsCalled() {
        XCTAssertTrue(SettingsHelp.openAIConnection.contains("\n\(SettingsFold.connectionOptions.title):\n"))
    }

    private func field(_ identifier: String, in view: some View) throws -> InspectableView<ViewType.TextField> {
        try view.inspect()
            .find(DraftTextField.self) { try $0.accessibilityIdentifier() == identifier }
            .find(ViewType.TextField.self)
    }

    private func settingsWithACustomHeader() throws -> AppSettings {
        let settings = try makeIsolatedSettings()
        settings.protocolProvider = .openAICompatible
        settings.openAIAPIKeyPlacement = .customHeader
        settings.openAIEndpoint = "http://saved:1/v1"
        settings.openAIAPIKeyHeaderName = "x-saved"
        return settings
    }

    func testTheEndpointIsWrittenOnReturnAndNotWhileTyping() throws {
        let settings = try settingsWithACustomHeader()
        let field = try field(A11yID.openAIEndpointField, in: connectionSection(settings))

        try field.setInput("http://gpu-box:80")
        XCTAssertEqual(settings.openAIEndpoint, "http://saved:1/v1")
        XCTAssertEqual(try field.input(), "http://gpu-box:80")

        try field.callOnSubmit()
        XCTAssertEqual(settings.openAIEndpoint, "http://gpu-box:80")
        XCTAssertEqual(settings.openAIAPIKeyHeaderName, "x-saved")
    }

    func testTheHeaderNameIsWrittenWhenTheFieldIsLeftAndNotWhileTyping() throws {
        let settings = try settingsWithACustomHeader()
        let field = try field(A11yID.openAIAPIKeyHeaderNameField, in: connectionSection(settings))

        try field.setInput("x-typed")
        XCTAssertEqual(settings.openAIAPIKeyHeaderName, "x-saved")

        try field.callOnChange(oldValue: true, newValue: false)
        XCTAssertEqual(settings.openAIAPIKeyHeaderName, "x-typed")
        XCTAssertEqual(settings.openAIEndpoint, "http://saved:1/v1")
    }

    /// A field can go away while another one is typed into.
    func testLeavingAFieldTakesOnlyThatField() throws {
        let settings = try settingsWithACustomHeader()
        let drafts = OpenAIConnectionDrafts(settings: settings)
        let view = OpenAIConnectionSection(settings: settings, openAIKey: APIKeyDraft(settings.storedOpenAIKey), drafts: drafts)
        drafts[\.openAIEndpoint] = "http://gpu-b"
        let header = try field(A11yID.openAIAPIKeyHeaderNameField, in: view)

        try header.setInput("x-typed")
        try header.callOnDisappear()

        XCTAssertEqual(settings.openAIAPIKeyHeaderName, "x-typed")
        XCTAssertEqual(settings.openAIEndpoint, "http://saved:1/v1")
        XCTAssertEqual(drafts[\.openAIEndpoint], "http://gpu-b")
    }

    func testTheHeaderNameWarningFollowsTheTyping() throws {
        let settings = try settingsWithACustomHeader()
        let view = connectionSection(settings)
        let warning = A11yID.openAIAPIKeyHeaderNameWarning
        XCTAssertThrowsError(try view.inspect().find(viewWithAccessibilityIdentifier: warning))

        try field(A11yID.openAIAPIKeyHeaderNameField, in: view).setInput("Content-Type")

        XCTAssertNoThrow(try view.inspect().find(viewWithAccessibilityIdentifier: warning))
        XCTAssertEqual(settings.openAIAPIKeyHeaderName, "x-saved")
    }

    func testClosingTheSettingsWindowWritesWhatWasTyped() throws {
        let settings = try settingsWithACustomHeader()
        let drafts = ProtocolAPIKeyDrafts(settings: settings)
        drafts.connection[\.openAIEndpoint] = "http://typed:2/v1"
        let window = NSWindow()
        window.identifier = NSUserInterfaceItemIdentifier("settings")

        drafts.settingsWindowWillClose(Notification(name: NSWindow.willCloseNotification, object: window))

        XCTAssertEqual(settings.openAIEndpoint, "http://typed:2/v1")
        XCTAssertEqual(settings.openAIAPIKeyHeaderName, "x-saved")
    }

    func testFetchModelsWritesWhatWasTypedFirst() throws {
        let settings = try settingsWithACustomHeader()
        // Refused at once: the button asks the server that was typed.
        let drafts = ProtocolAPIKeyDrafts(settings: settings)
        drafts.connection[\.openAIEndpoint] = "http://127.0.0.1:9/v1"

        try MeetingNotesSettingsView(settings: settings, apiKeyDrafts: drafts).inspect()
            .find(viewWithAccessibilityIdentifier: A11yID.openAIRefreshModelsButton).button().tap()

        XCTAssertEqual(settings.openAIEndpoint, "http://127.0.0.1:9/v1")
    }

    func testSwitchingHandsWhatWasTypedToTheConnectionBeingLeft() throws {
        let settings = try settingsWithACustomHeader()
        let work = settings.activeOpenAIConnectionID
        settings.addOpenAIConnection()
        let local = settings.activeOpenAIConnectionID
        let drafts = ProtocolAPIKeyDrafts(settings: settings)
        drafts.connection[\.openAIEndpoint] = "http://typed:2/v1"

        try MeetingNotesSettingsView(settings: settings, apiKeyDrafts: drafts).inspect()
            .find(viewWithAccessibilityIdentifier: A11yID.openAIConnectionPicker)
            .find(ViewType.Picker.self)
            .select(value: UUID?.some(work))

        XCTAssertEqual(settings.openAIEndpoint, "http://saved:1/v1")
        XCTAssertEqual(drafts.connection[\.openAIEndpoint], "http://saved:1/v1")
        settings.selectOpenAIConnection(local)
        XCTAssertEqual(settings.openAIEndpoint, "http://typed:2/v1")
    }

    /// A value changed behind the field is not an edit to write back.
    func testCommittingWithoutAnEditWritesNothing() throws {
        let settings = try settingsWithACustomHeader()
        let drafts = OpenAIConnectionDrafts(settings: settings)
        settings.openAIEndpoint = "http://elsewhere:3/v1"

        drafts.commit()

        XCTAssertEqual(settings.openAIEndpoint, "http://elsewhere:3/v1")
    }

    func testLeavingTheModelFieldTakesOnlyTheModel() throws {
        let settings = try settingsWithACustomHeader()
        let drafts = ProtocolAPIKeyDrafts(settings: settings)
        drafts.connection[\.openAIEndpoint] = "http://gpu-b"
        let model = try field(A11yID.openAIModelField, in: MeetingNotesSettingsView(settings: settings, apiKeyDrafts: drafts))

        try model.setInput("qwen3-32b")
        try model.callOnDisappear()

        XCTAssertEqual(settings.openAIModel, "qwen3-32b")
        XCTAssertEqual(settings.openAIEndpoint, "http://saved:1/v1")
        XCTAssertEqual(drafts.connection[\.openAIEndpoint], "http://gpu-b")
    }

    func testTheModelIsWrittenOnReturnAndNotWhileTyping() throws {
        let settings = try settingsWithACustomHeader()
        settings.openAIModel = "saved-model"
        let field = try field(A11yID.openAIModelField, in: MeetingNotesSettingsView(
            settings: settings, apiKeyDrafts: ProtocolAPIKeyDrafts(settings: settings),
        ))

        try field.setInput("qwen3-32b")
        XCTAssertEqual(settings.openAIModel, "saved-model")
        XCTAssertEqual(try field.input(), "qwen3-32b")

        try field.callOnSubmit()
        XCTAssertEqual(settings.openAIModel, "qwen3-32b")
        XCTAssertEqual(settings.openAIEndpoint, "http://saved:1/v1")
    }
}

/// The connection section without a navigator, so with its group open.
@MainActor
func connectionSection(_ settings: AppSettings) -> OpenAIConnectionSection {
    OpenAIConnectionSection(
        settings: settings, openAIKey: APIKeyDraft(settings.storedOpenAIKey),
        drafts: OpenAIConnectionDrafts(settings: settings),
    )
}
