import AppKit
@testable import Core
@testable import MeetingTranscriber
import SwiftUI
import XCTest

/// macOS may ask the user before it hands out a Keychain entry, and the call
/// that reads it returns only once they answered. The Settings window must go on
/// working meanwhile.
@MainActor
final class SettingsKeychainWaitTests: XCTestCase {
    private let keychain = StandInKeychain()

    func testThePanesOpenWhileMacOSAsksAboutEveryKey() throws {
        let settings = try makeIsolatedSettings(keychain: keychain)
        settings.openAIEndpoint = "http://127.0.0.1:9/v1"
        settings.notionExportEnabled = true
        settings.notionDatabaseID = StubNotionSettingsClient.databaseID
        let accounts = settings.keyAccounts
        accounts.forEach(keychain.ask)
        addTeardownBlock { [keychain] in accounts.forEach(keychain.answer) }

        let navigator = SettingsNavigator { _ in }
        XCTAssertFalse(navigator.isNotionConnected(settings), "the search asks before Integrations is open")
        pump { [keychain] in keychain.count(.exists, settings.storedNotionKey.account) == 1 }
        XCTAssertEqual(keychain.count(.exists, settings.storedNotionKey.account), 1)
        for provider in ProtocolProvider.allCases where provider != .none {
            settings.protocolProvider = provider
            show(MeetingNotesSettingsView(settings: settings))
            show(Form { NotionExportSettingsView(settings: settings) }.environment(navigator))
        }

        XCTAssertTrue(accounts.allSatisfy { keychain.count(.read, $0) > 0 }, "the panes did not ask for the keys at all")
        XCTAssertEqual(keychain.calls.filter(\.onMainThread), [])
        XCTAssertGreaterThanOrEqual(keychain.waiting, accounts.count, "all of this went on while macOS was asking")
    }

    /// The results are drawn before the answer is there, so it must redraw them.
    func testTheSearchIsToldWhenTheAnswerArrives() async throws {
        let settings = try makeIsolatedSettings(keychain: keychain)
        settings.notionExportEnabled = true
        settings.notionDatabaseID = StubNotionSettingsClient.databaseID
        settings.notionAPIKey = "ntn_saved"
        let navigator = SettingsNavigator { _ in }
        let changed = expectation(description: "what the search read has changed")
        withObservationTracking {
            XCTAssertFalse(navigator.isNotionConnected(settings))
        } onChange: { changed.fulfill() }
        await fulfillment(of: [changed], timeout: 5)
        await waitFor(navigator.isNotionConnected(settings), timeout: .seconds(5))
        XCTAssertTrue(navigator.isNotionConnected(settings))
    }

    private func show(_ view: some View) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 660, height: 900), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view)
        pump { window.contentView?.descendants(of: NSSecureTextField.self).isEmpty == false }
        // What the pane starts as it appears, the list of models for one, runs only now.
        pump(timeout: 0.5) { false }
        window.contentView = NSView()
        window.close()
    }
}

extension AppSettings {
    /// Every account the panes read a key from. The App Store build has no Claude key.
    var keyAccounts: [String] {
        var accounts = [storedOpenAIKey.account, storedNotionKey.account]
        #if !APPSTORE
            accounts.append(storedClaudeKey.account)
        #endif
        return accounts
    }
}
