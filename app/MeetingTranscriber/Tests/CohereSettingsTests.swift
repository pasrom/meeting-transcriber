@testable import Core
import FluidAudio
@testable import MeetingTranscriber
@testable import SpeechProcessing
import XCTest

/// The Cohere settings: the engine choice, the variant, and the language,
/// which Cohere supports for 14 languages only.
final class CohereSettingsTests: XCTestCase {
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var defaults: UserDefaults!
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        suiteName = "CohereSettingsTests-\(getpid())-\(UUID().uuidString)"
        defaults = DefaultsSuite.open(suiteName)
    }

    override func tearDown() {
        DefaultsSuite.remove(suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    private func makeSettings() -> AppSettings {
        AppSettings(defaults: defaults, apiKeyAccount: "CohereSettingsTests-\(UUID().uuidString)")
    }

    // MARK: - Engine

    func testCohereIsOptInAndNeverTheDefault() {
        let settings = makeSettings()

        XCTAssertEqual(settings.transcriptionEngine, .whisperKit)
        XCTAssertTrue(TranscriptionEngineSetting.availableCases.contains(.cohere))
        XCTAssertTrue(TranscriptionEngineSetting.cohere.label.contains("Beta"))
    }

    /// Cohere has no in-memory re-transcribe hook, so the live-caption gate
    /// must not route auto-detect captions to it.
    @MainActor
    func testCohereHasNoLiveReTranscribeHook() {
        XCTAssertFalse(TranscriptionEngineSetting.cohere.supportsLiveTranscription)
        XCTAssertFalse(CohereEngine() is any StreamingTranscribingEngine)
    }

    func testEngineVariantAndLanguagePersist() {
        defaults = InMemoryDefaults()
        let settings = makeSettings()
        settings.transcriptionEngine = .cohere
        settings.cohereModel = .full
        settings.cohereLanguage = "nl"

        let reloaded = makeSettings()

        XCTAssertEqual(reloaded.transcriptionEngine, .cohere)
        XCTAssertEqual(reloaded.cohereModel, .full)
        XCTAssertEqual(reloaded.cohereLanguage, "nl")
    }

    func testTheVariantDefaultsToNano() {
        XCTAssertEqual(makeSettings().cohereModel, .nano)
    }

    // MARK: - Language list

    /// The picker offers exactly the languages the model was trained on, plus
    /// detection; a language outside them cannot be chosen.
    func testThePickerOffersExactlyCoheresLanguagesAndDetection() {
        let codes = Set(PickerLanguages.cohere.map(\.code))

        XCTAssertEqual(codes, Set(CohereAsrConfig.Language.allCases.map(\.rawValue)).union([""]))
        XCTAssertEqual(PickerLanguages.cohere.count, 15)
    }

    // MARK: - Initial language

    /// A user switching from WhisperKit keeps the language they set there when
    /// Cohere supports it, and gets detection when it does not.
    func testTheFirstCohereLanguageFollowsAWhisperKitLanguageCohereSupports() {
        defaults.set("nl", forKey: "whisperLanguage")
        XCTAssertEqual(makeSettings().cohereLanguage, "nl")
    }

    func testTheFirstCohereLanguageIsDetectionForALanguageCohereLacks() {
        defaults.set("sv", forKey: "whisperLanguage")
        XCTAssertEqual(makeSettings().cohereLanguage, "")
    }

    func testTheFirstCohereLanguageFollowsTheWhisperKitDefault() {
        XCTAssertEqual(makeSettings().cohereLanguage, "de")
    }

    /// The derived language is written once, so changing the WhisperKit
    /// language later does not move Cohere's along with it.
    func testTheDerivedLanguageIsFixedAfterTheFirstLaunch() {
        _ = makeSettings()
        defaults.set("nl", forKey: "whisperLanguage")

        XCTAssertEqual(makeSettings().cohereLanguage, "de")
    }

    func testAStoredCohereLanguageIsKept() {
        defaults.set("sv", forKey: "whisperLanguage")
        defaults.set("ja", forKey: "cohereLanguage")
        XCTAssertEqual(makeSettings().cohereLanguage, "ja")
    }

    // MARK: - Effective language

    func testAnEmptyLanguageMeansDetection() {
        let settings = makeSettings()
        settings.cohereLanguage = ""

        XCTAssertEqual(settings.cohereLanguageSelection, .detect)
        XCTAssertNil(settings.cohereLanguageOrNil)
    }

    func testASupportedLanguageIsNamed() {
        let settings = makeSettings()
        settings.cohereLanguage = "nl"

        XCTAssertEqual(settings.cohereLanguageSelection, .language("nl"))
        XCTAssertEqual(settings.cohereLanguageOrNil, "nl")
    }

    /// A stored code Cohere does not know (written by another build or by
    /// hand) is never passed on as if it were valid: the model detects the
    /// language instead, and Settings says so (`CohereSettingsRows`).
    func testAStaleUnsupportedLanguageFallsBackToDetectionVisibly() {
        defaults.set("sv", forKey: "cohereLanguage")
        let settings = makeSettings()

        XCTAssertEqual(settings.cohereLanguage, "sv", "the stored value is kept, not rewritten")
        XCTAssertEqual(settings.cohereLanguageSelection, .unsupported("sv"))
        XCTAssertNil(settings.cohereLanguageOrNil)
    }

    func testTheActiveEngineLanguageFollowsCohereWhenItIsActive() {
        let settings = makeSettings()
        settings.transcriptionEngine = .cohere
        settings.whisperLanguage = "de"
        settings.cohereLanguage = "nl"
        XCTAssertEqual(settings.activeEngineLanguageOrNil, "nl")

        settings.cohereLanguage = "sv"
        XCTAssertNil(settings.activeEngineLanguageOrNil, "an unsupported code is detection, for captions too")
    }
}
