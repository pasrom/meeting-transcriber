@testable import Core
@testable import MeetingTranscriber
@testable import SpeechProcessing
import XCTest

/// `AppSettings` validates its WhisperKit folder and Cohere language through the
/// checks the engine layer passes in (`SpeechSettingsSupport`). These pin both
/// halves of that seam: the settings use only what they were given, already in
/// `init`, and the init every caller uses gives them the engines' real checks.
final class SpeechSettingsSupportTests: XCTestCase {
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var defaults: UserDefaults!
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        suiteName = "SpeechSettingsSupportTests-\(getpid())-\(UUID().uuidString)"
        defaults = DefaultsSuite.open(suiteName)
    }

    override func tearDown() {
        DefaultsSuite.remove(suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    /// Answers neither engine would give: an existing folder is reported missing,
    /// and only the made-up code "xx" counts as a Cohere language.
    private static let fake = SpeechSettingsSupport(
        checkWhisperKitModelFolder: { _ in .folderUnavailable },
        cohereSupports: { $0 == "xx" },
    )

    private func pickedFolder() throws -> URL {
        let folder = try makeTempDirectory(prefix: "speech-support")
        defaults.set(true, forKey: "whisperKitCustomModelEnabled")
        defaults.set(folder.path, forKey: "whisperKitCustomModelFolderPath")
        return folder
    }

    // MARK: - The settings use what they were given

    func testInitValidatesThePickedFolderWithTheGivenCheck() throws {
        _ = try pickedFolder()

        let settings = AppSettings(speechSupport: Self.fake, defaults: defaults, apiKeyAccount: "SpeechSettingsSupportTests")

        XCTAssertEqual(settings.whisperKitCustomModelValidation, .folder(.folderUnavailable))
    }

    func testInitDerivesTheFirstCohereLanguageWithTheGivenCheck() {
        defaults.set("xx", forKey: "whisperLanguage")

        let settings = AppSettings(speechSupport: Self.fake, defaults: defaults, apiKeyAccount: "SpeechSettingsSupportTests")

        XCTAssertEqual(settings.cohereLanguage, "xx")
        XCTAssertEqual(settings.cohereLanguageSelection, .language("xx"))
        settings.cohereLanguage = "de"
        XCTAssertEqual(settings.cohereLanguageSelection, .unsupported("de"))
    }

    // MARK: - The init callers use passes the engines' checks

    func testTheDefaultInitChecksFoldersLikeTheWhisperKitLoad() throws {
        let folder = try pickedFolder()

        let settings = AppSettings(defaults: defaults, apiKeyAccount: "SpeechSettingsSupportTests")

        XCTAssertEqual(settings.whisperKitCustomModelValidation, WhisperKitLocalSnapshot.checkModelFolder(folder).map { .folder($0) })
    }

    func testTheDefaultInitKnowsCoheresLanguages() {
        defaults.set("xx", forKey: "whisperLanguage")
        XCTAssertEqual(AppSettings(defaults: defaults, apiKeyAccount: "SpeechSettingsSupportTests").cohereLanguage, "")

        let settings = AppSettings(defaults: defaults, apiKeyAccount: "SpeechSettingsSupportTests")
        settings.cohereLanguage = "nl"
        XCTAssertEqual(settings.cohereLanguageSelection, .language("nl"))
        settings.cohereLanguage = "sv"
        XCTAssertEqual(settings.cohereLanguageSelection, .unsupported("sv"))
    }
}
