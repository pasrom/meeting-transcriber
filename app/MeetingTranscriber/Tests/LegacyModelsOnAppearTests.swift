import AppKit
@testable import Core
@testable import MeetingTranscriber
@testable import SpeechProcessing
import SwiftUI
import XCTest

/// The other tests of the old WhisperKit models look for them themselves; in the
/// app the Transcription pane does, and without it their row would never come.
@MainActor
final class LegacyModelsOnAppearTests: XCTestCase {
    func testThePaneLooksForOldModelsWhenItAppears() throws {
        let state = try SettingsCatalogSituation.modelsNotLookedForYet(self)
        XCTAssertFalse(state.isVisible)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 660, height: 900), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = try NSHostingView(rootView: TranscriptionSettingsView(
            settings: makeIsolatedSettings(), whisperKitEngine: WhisperKitEngine(), parakeetEngine: ParakeetEngine(), legacyModels: state,
        ))
        addTeardownBlock { @MainActor in window.close() }
        pump { state.isVisible }
        XCTAssertEqual(state.models.map(\.variant), ["openai_whisper-small"])
    }
}
