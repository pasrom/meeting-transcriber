import AppKit
@testable import Core
@testable import MeetingTranscriber
import ViewInspector
import XCTest

/// The meeting-notes API keys are Keychain items. Typing into their fields must
/// stay in a draft and reach the Keychain once, when the field is left, so a
/// half-typed key is never what a job that starts meanwhile reads. The commit
/// triggers of the field itself are pinned in `DraftTextFieldTests`; these pin
/// the drafts object and that each field is wired to its own key.
@MainActor
final class ProtocolAPIKeyDraftsTests: XCTestCase {
    private func closeNotification(ofWindow id: String) -> Notification {
        let window = NSWindow()
        window.identifier = NSUserInterfaceItemIdentifier(id)
        return Notification(name: NSWindow.willCloseNotification, object: window)
    }

    // MARK: - Drafts

    func testDraftsStartFromTheStoredKeys() async throws {
        let settings = try makeIsolatedSettings()
        settings.openAIAPIKey = "sk-stored"

        let drafts = ProtocolAPIKeyDrafts(settings: settings)
        await drafts.openAI.reading?.value

        XCTAssertEqual(drafts.openAI.text, "sk-stored")
        XCTAssertEqual(drafts.openAI.saved, "sk-stored")
    }

    /// Closing the Settings window only hides it, so neither a focus change nor
    /// `onDisappear` reaches the field, and a key typed but never confirmed would
    /// stay in the field while the Keychain kept the old one.
    func testClosingTheSettingsWindowCommitsAnEditedKey() async throws {
        let settings = try makeIsolatedSettings()
        let drafts = ProtocolAPIKeyDrafts(settings: settings)
        await drafts.openAI.reading?.value
        drafts.openAI.text = "sk-typed"

        drafts.settingsWindowWillClose(closeNotification(ofWindow: "settings"))

        XCTAssertEqual(settings.openAIAPIKey, "sk-typed")
        XCTAssertEqual(drafts.openAI.saved, "sk-typed")
    }

    func testClosingAnotherWindowCommitsNothing() async throws {
        let settings = try makeIsolatedSettings()
        let drafts = ProtocolAPIKeyDrafts(settings: settings)
        await drafts.openAI.reading?.value
        drafts.openAI.text = "sk-typed"

        drafts.settingsWindowWillClose(closeNotification(ofWindow: "speaker-naming"))

        XCTAssertEqual(settings.openAIAPIKey, "")
    }

    /// An unchanged draft must not be written: clearing an empty draft would be
    /// a Keychain delete, and a write re-runs the settings observers.
    func testCommitPendingLeavesAnUnchangedKeyAlone() async throws {
        let settings = try makeIsolatedSettings()
        settings.openAIAPIKey = "sk-stored"
        let drafts = ProtocolAPIKeyDrafts(settings: settings)
        await drafts.openAI.reading?.value
        settings.openAIAPIKey = "sk-changed-elsewhere"

        drafts.commitPending()

        XCTAssertEqual(settings.openAIAPIKey, "sk-changed-elsewhere")
    }

    // MARK: - Field wiring (one per control)

    private func secureField(
        _ identifier: String, in view: MeetingNotesSettingsView,
    ) throws -> InspectableView<ViewType.SecureField> {
        try view.inspect()
            .find(DraftTextField.self) { try $0.accessibilityIdentifier() == identifier }
            .find(ViewType.SecureField.self)
    }

    func testOpenAIKeyFieldKeepsTypingInTheDraftAndCommitsOnSubmit() async throws {
        let settings = try makeIsolatedSettings()
        settings.protocolProvider = .openAICompatible
        let drafts = ProtocolAPIKeyDrafts(settings: settings)
        await drafts.openAI.reading?.value
        let view = MeetingNotesSettingsView(settings: settings, apiKeyDrafts: drafts)
        let field = try secureField(A11yID.openAIAPIKeyField, in: view)

        try field.setInput("sk-half")
        XCTAssertEqual(settings.openAIAPIKey, "", "a keystroke must not reach the Keychain")
        XCTAssertEqual(drafts.openAI.text, "sk-half")

        try field.callOnSubmit()
        XCTAssertEqual(settings.openAIAPIKey, "sk-half")
    }

    #if !APPSTORE
        func testClaudeKeyFieldKeepsTypingInTheDraftAndCommitsOnSubmit() async throws {
            let settings = try makeIsolatedSettings()
            settings.protocolProvider = .claudeCLI
            let drafts = ProtocolAPIKeyDrafts(settings: settings)
            await drafts.claude.reading?.value
            let view = MeetingNotesSettingsView(settings: settings, apiKeyDrafts: drafts)
            let field = try secureField(A11yID.claudeAPIKeyField, in: view)

            try field.setInput("sk-ant-half")
            XCTAssertEqual(settings.claudeAPIKey, "", "a keystroke must not reach the Keychain")
            XCTAssertEqual(drafts.claude.text, "sk-ant-half")

            try field.callOnSubmit()
            XCTAssertEqual(settings.claudeAPIKey, "sk-ant-half")
            XCTAssertEqual(settings.openAIAPIKey, "", "each field commits to its own key")
        }
    #endif
}
