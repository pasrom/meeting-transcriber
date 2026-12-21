@testable import Core
@testable import MeetingTranscriber
@testable import SpeechProcessing
import ViewInspector
import XCTest

/// The live-caption footnotes in Settings → Transcription.
@MainActor
final class TranscriptionSettingsCaptionFootnoteTests: XCTestCase {
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var defaults: UserDefaults!
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var suiteName: String!

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "TranscriptionSettingsCaptionFootnoteTests-\(getpid())-\(UUID().uuidString)"
        guard let suite = DefaultsSuite.open(suiteName) else {
            XCTFail("could not create test UserDefaults suite")
            return
        }
        defaults = suite
    }

    override func tearDown() async throws {
        if let suiteName { DefaultsSuite.remove(suiteName) }
        defaults = nil
        suiteName = nil
        try await super.tearDown()
    }

    private func makeSettings() -> AppSettings {
        AppSettings(defaults: defaults)
    }

    /// WhisperKit detects the language before captioning, so auto-detect can stream English.
    func testWhisperKitAutoDetectFootnoteSaysEnglishStreams() throws {
        let settings = makeSettings()
        settings.transcriptionEngine = .whisperKit
        settings.whisperLanguage = ""
        let view = CaptionsSettingsView(
            settings: settings,
            whisperKitEngine: WhisperKitEngine(),
            parakeetEngine: ParakeetEngine(),
        )
        let footnote = CaptionsSettingsView.captionBackendFootnote(
            strategy: .reTranscribe, languageIsSet: false, detectsLanguage: true,
        )
        XCTAssertTrue(footnote.contains("English then streams"))
        XCTAssertEqual(try view.captionModeHelp(), CaptionModeSettings.modeHelp + footnote)
    }

    /// Parakeet has no language detector, so its auto-detect captions stay on re-transcribe.
    func testParakeetAutoDetectFootnoteKeepsReTranscribe() throws {
        let settings = makeSettings()
        settings.transcriptionEngine = .parakeet
        let view = CaptionsSettingsView(
            settings: settings,
            whisperKitEngine: WhisperKitEngine(),
            parakeetEngine: ParakeetEngine(),
        )
        let footnote = CaptionsSettingsView.captionBackendFootnote(
            strategy: .reTranscribe, languageIsSet: false, detectsLanguage: false,
        )
        XCTAssertTrue(footnote.contains("Auto-detect uses the standard re-transcribe engine"))
        XCTAssertEqual(try view.captionModeHelp(), CaptionModeSettings.modeHelp + footnote)
    }

    /// English as the transcription language routes captions to the Parakeet
    /// streaming model, whichever engine transcribes.
    func testEnglishFootnoteNamesTheParakeetStreamingModel() throws {
        let settings = makeSettings()
        settings.transcriptionEngine = .whisperKit
        settings.whisperLanguage = "en"
        let view = CaptionsSettingsView(
            settings: settings,
            whisperKitEngine: WhisperKitEngine(),
            parakeetEngine: ParakeetEngine(),
        )
        let footnote = CaptionsSettingsView.captionBackendFootnote(
            strategy: CaptionsSettingsView.captionStrategy(for: settings), languageIsSet: true, detectsLanguage: true,
        )
        XCTAssertTrue(footnote.contains("English uses the low-latency Parakeet streaming model"), footnote)
        XCTAssertEqual(try view.captionModeHelp(), CaptionModeSettings.modeHelp + footnote)
    }

    /// A hidden bar pauses a recording's captions when no caption file is saved
    /// (`LiveCaptionsGate.captionsPaused`) and stops standalone captions; both the
    /// toggle help and a visible footnote in Settings state the rule.
    func testOverlayToggleHelpStatesHiddenOverlayPauseRule() throws {
        let view = CaptionsSettingsView(
            settings: makeSettings(),
            whisperKitEngine: WhisperKitEngine(),
            parakeetEngine: ParakeetEngine(),
        )
        let inspected = try view.inspect()
        let help = try inspected.find(viewWithAccessibilityIdentifier: A11yID.liveCaptionsOverlayToggle)
            .help().string()

        XCTAssertEqual(help, CaptionsSettingsView.overlayHelp)
        XCTAssertTrue(help.contains("Save captions off"))
        XCTAssertTrue(help.contains("captions pause"))
        XCTAssertNoThrow(try inspected.find(text: CaptionsSettingsView.overlayHelp))

        let englishFootnote = CaptionsSettingsView.captionBackendFootnote(
            strategy: .englishStreaming, languageIsSet: true, detectsLanguage: true,
        )
        XCTAssertTrue(englishFootnote.contains("Parakeet streaming"))
    }
}

extension CaptionsSettingsView {
    /// The "Show captions" picker's hover help.
    func captionModeHelp() throws -> String {
        try inspect().find(viewWithAccessibilityIdentifier: A11yID.captionModePicker).help().string()
    }
}
