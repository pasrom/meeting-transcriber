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

    func testOpenAIEndpointFieldWritesBackToSettings() throws {
        let settings = try makeIsolatedSettings()
        settings.protocolProvider = .openAICompatible
        XCTAssertNotEqual(settings.openAIEndpoint, "http://gpu-box:8080/v1", "precondition: the input must differ from the stored value")

        try MeetingNotesSettingsView(settings: settings).inspect()
            .find(viewWithAccessibilityIdentifier: A11yID.openAIEndpointField)
            .find(ViewType.TextField.self)
            .setInput("http://gpu-box:8080/v1")

        XCTAssertEqual(settings.openAIEndpoint, "http://gpu-box:8080/v1")
    }

    func testOpenAIModelFieldWritesBackToSettings() throws {
        let settings = try makeIsolatedSettings()
        settings.protocolProvider = .openAICompatible
        XCTAssertNotEqual(settings.openAIModel, "qwen3-32b", "precondition: the input must differ from the stored value")

        try MeetingNotesSettingsView(settings: settings).inspect()
            .find(viewWithAccessibilityIdentifier: A11yID.openAIModelField)
            .find(ViewType.TextField.self)
            .setInput("qwen3-32b")

        XCTAssertEqual(settings.openAIModel, "qwen3-32b")
    }
}

/// The connection section without a navigator, so with its group open.
@MainActor
func connectionSection(_ settings: AppSettings) -> OpenAIConnectionSection {
    OpenAIConnectionSection(settings: settings, apiKeyDrafts: ProtocolAPIKeyDrafts(settings: settings))
}
