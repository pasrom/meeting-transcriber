import AppKit
@testable import Core
@testable import MeetingTranscriber
import SwiftUI
import XCTest

/// An empty field for a key or token has no border until it is clicked, so
/// without a grey text there is nothing to see where it is.
@MainActor
final class KeyFieldPromptTests: XCTestCase {
    /// What each secret field of the view shows while it is empty, as AppKit draws it.
    private func prompts(_ view: some View) -> [String] {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 660, height: 1200), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view)
        addTeardownBlock { @MainActor in window.close() }
        let fields = { window.contentView?.descendants(of: NSSecureTextField.self) ?? [] }
        pump { !fields().isEmpty }
        let texts = { fields().map { $0.placeholderAttributedString?.string ?? $0.placeholderString ?? "" } }
        pump { !texts().contains { $0.hasPrefix("Reading") } }
        return texts()
    }

    func testTheKeyOfEachProviderCanBeLeftOut() throws {
        let settings = try makeIsolatedSettings()
        for provider in ProtocolProvider.allCases where provider != .none {
            settings.protocolProvider = provider
            XCTAssertEqual(prompts(MeetingNotesSettingsView(settings: settings)), ["Enter key (optional)"], "\(provider)")
        }
    }

    func testTheTokenForNotionShowsWhatOneLooksLike() throws {
        let settings = try makeIsolatedSettings()
        settings.notionExportEnabled = true
        let model = NotionExportSettingsModel(settings: settings) { _ in StubNotionSettingsClient() }
        XCTAssertEqual(prompts(Form { NotionExportSettingsView(settings: settings, model: model) }.formStyle(.grouped)), ["ntn_... or secret_..."])
    }
}
