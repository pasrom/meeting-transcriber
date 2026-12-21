@testable import Core
@testable import MeetingTranscriber
@testable import SpeechProcessing
import ViewInspector
import XCTest

/// Settings → Transcription with Cohere selected: the variant and language
/// pickers, the stale-language warning, the vocabulary note and the load
/// failure; and the caption footnote, which Settings → Captions shows. One
/// test per control, each through the pane the app builds.
@MainActor
final class CohereSettingsViewTests: XCTestCase {
    private func makeSettings(engine: TranscriptionEngineSetting = .cohere) throws -> AppSettings {
        let settings = try makeIsolatedSettings()
        settings.transcriptionEngine = engine
        return settings
    }

    private func makeView(settings: AppSettings, cohereEngine: CohereEngine = CohereEngine()) -> TranscriptionSettingsView {
        TranscriptionSettingsView(
            settings: settings,
            whisperKitEngine: WhisperKitEngine(),
            parakeetEngine: ParakeetEngine(),
            cohereEngine: cohereEngine,
        )
    }

    // MARK: - Variant

    func testTheModelPickerWritesTheVariant() throws {
        let settings = try makeSettings()
        let picker = try makeView(settings: settings).inspect()
            .find(viewWithAccessibilityIdentifier: A11yID.cohereModelPicker)
            .picker()

        try picker.select(value: CohereModelVariant.full)

        XCTAssertEqual(settings.cohereModel, .full)
    }

    /// The hint carries size, memory and speed, and says where it was measured.
    func testTheSelectedVariantsHintIsShown() throws {
        let settings = try makeSettings()
        settings.cohereModel = .full
        let view = try makeView(settings: settings).inspect()

        XCTAssertNoThrow(try view.find(text: CohereModelVariant.full.hint))
        XCTAssertThrowsError(try view.find(text: CohereModelVariant.nano.hint))
        for variant in CohereModelVariant.allCases {
            XCTAssertTrue(variant.hint.contains("GB"), "\(variant)")
            XCTAssertTrue(variant.hint.contains("times real time"), "\(variant)")
            XCTAssertTrue(variant.hint.contains("Measured on an M3 Max"), "\(variant)")
        }
    }

    func testTheRowsAppearOnlyForCohere() throws {
        for engine in TranscriptionEngineSetting.allCases {
            let view = try makeView(settings: makeSettings(engine: engine)).inspect()
            let found = (try? view.find(viewWithAccessibilityIdentifier: A11yID.cohereModelPicker)) != nil
            XCTAssertEqual(found, engine == .cohere, "\(engine)")
        }
    }

    // MARK: - Language

    func testTheLanguagePickerWritesTheLanguage() throws {
        let settings = try makeSettings()
        let picker = try makeView(settings: settings).inspect()
            .find(viewWithAccessibilityIdentifier: A11yID.cohereLanguagePicker)
            .picker()

        try picker.select(value: "ja")

        XCTAssertEqual(settings.cohereLanguage, "ja")
        let labels = try picker.findAll(ViewType.Text.self).map { try $0.string() }
        // The picker's own label comes last in ViewInspector's walk.
        XCTAssertEqual(labels, PickerLanguages.cohere.map(\.label) + ["Language"], "Cohere's 14 languages and detection")
    }

    /// A stale code gets a warning that names it and says what happens instead;
    /// a supported language or detection gets none.
    func testAnUnsupportedStoredLanguageIsExplainedNextToThePicker() throws {
        let settings = try makeSettings()
        settings.cohereLanguage = "sv"

        let warning = try makeView(settings: settings).inspect()
            .find(viewWithAccessibilityIdentifier: A11yID.cohereLanguageWarning)
            .text().string()

        XCTAssertTrue(warning.contains("\"sv\""), warning)
        XCTAssertTrue(warning.contains("detects the language"), warning)

        for code in ["", "nl"] {
            settings.cohereLanguage = code
            XCTAssertThrowsError(
                try makeView(settings: settings).inspect().find(viewWithAccessibilityIdentifier: A11yID.cohereLanguageWarning),
                "code \(code)",
            )
        }
    }

    // MARK: - Vocabulary

    /// Cohere reads no vocabulary file, so the switch and the file row are
    /// disabled with a note; the stored choice is kept for the other engines.
    func testTheVocabularyControlsAreDisabledWithANoteForCohere() throws {
        let settings = try makeSettings()
        settings.customVocabularyEnabled = true
        let section = try makeView(settings: settings).inspect()
            .find(viewWithAccessibilityIdentifier: A11yID.vocabularySection)

        XCTAssertTrue(try section.find(viewWithAccessibilityIdentifier: A11yID.customVocabularyToggle).isDisabled())
        XCTAssertTrue(try section.find(viewWithAccessibilityIdentifier: A11yID.customVocabularyPathField).isDisabled())
        let note = try section.find(viewWithAccessibilityIdentifier: A11yID.cohereVocabularyNote).text().string()
        XCTAssertTrue(note.contains("terminology"), note)
        XCTAssertTrue(settings.customVocabularyEnabled)

        let parakeet = try makeView(settings: makeSettings(engine: .parakeet)).inspect()
            .find(viewWithAccessibilityIdentifier: A11yID.vocabularySection)
        XCTAssertFalse(try parakeet.find(viewWithAccessibilityIdentifier: A11yID.customVocabularyToggle).isDisabled())
        XCTAssertThrowsError(try parakeet.find(viewWithAccessibilityIdentifier: A11yID.cohereVocabularyNote))
    }

    // MARK: - Status

    /// The status line reads the Cohere engine, not another engine's state.
    func testTheStatusFollowsTheCohereEngine() async throws {
        let engine = CohereEngine(
            modelsRoot: FileManager.default.temporaryDirectory
                .appendingPathComponent("cohere-view-tests-\(UUID().uuidString)"),
        )
        engine.installModelLoadForTesting { _ in }
        await engine.loadModel()

        XCTAssertNoThrow(try makeView(settings: makeSettings(), cohereEngine: engine).inspect().find(text: "Model ready"))
    }

    func testAFailedLoadShowsItsReason() async throws {
        let engine = CohereEngine(
            modelsRoot: FileManager.default.temporaryDirectory
                .appendingPathComponent("cohere-view-tests-\(UUID().uuidString)"),
        )
        engine.installModelLoadForTesting { _ in throw CocoaError(.fileReadCorruptFile) }
        await engine.loadModel()
        let reason = try XCTUnwrap(engine.loadFailureReason)

        XCTAssertNoThrow(try makeView(settings: makeSettings(), cohereEngine: engine).inspect().find(text: reason))
    }

    // MARK: - Captions

    /// With Cohere on auto-detect there are no captions, and the footnote says
    /// so instead of naming a re-transcribe engine that does not run. The
    /// Captions pane shows it as text, not only as the picker's hover help.
    func testTheCaptionFootnoteSaysCohereHasNoCaptionPathOfItsOwn() throws {
        let settings = try makeSettings()
        settings.cohereLanguage = ""
        let footnote = CaptionsSettingsView.captionBackendFootnote(
            strategy: .none, languageIsSet: false, detectsLanguage: false,
        )
        let view = CaptionsSettingsView(
            settings: settings,
            whisperKitEngine: WhisperKitEngine(),
            parakeetEngine: ParakeetEngine(),
            cohereEngine: CohereEngine(),
        )

        XCTAssertTrue(footnote.contains("no live captions"), footnote)
        XCTAssertFalse(footnote.contains("re-transcribe"), footnote)
        XCTAssertEqual(try view.captionModeHelp(), CaptionModeSettings.modeHelp + footnote)
        XCTAssertNoThrow(try view.inspect().find(text: footnote))
    }

    /// A language with a streaming caption model keeps the backend text in the
    /// hover help only.
    func testTheCaptionFootnoteIsHoverOnlyWhileCohereHasCaptions() throws {
        let settings = try makeSettings()
        settings.cohereLanguage = "en"
        let footnote = CaptionsSettingsView.captionBackendFootnote(
            strategy: .englishStreaming, languageIsSet: true, detectsLanguage: false,
        )
        let view = CaptionsSettingsView(
            settings: settings,
            whisperKitEngine: WhisperKitEngine(),
            parakeetEngine: ParakeetEngine(),
            cohereEngine: CohereEngine(),
        )

        XCTAssertEqual(try view.captionModeHelp(), CaptionModeSettings.modeHelp + footnote)
        XCTAssertThrowsError(try view.inspect().find(text: footnote))
    }
}
