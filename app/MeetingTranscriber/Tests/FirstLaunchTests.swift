@testable import Core
@testable import MeetingTranscriber
import XCTest

@MainActor
// swiftlint:disable:next attributes balanced_xctest_lifecycle
final class FirstLaunchTests: XCTestCase {
    /// Read for the traces and written by the launch, as one domain is in the app.
    private let defaults = InMemoryDefaults()
    private var dataDir = URL(fileURLWithPath: "/")

    override func setUp() async throws {
        try await super.setUp()
        dataDir = try makeTempDirectory(prefix: "first-launch").appendingPathComponent("MeetingTranscriber")
    }

    private func traces() -> InstallTraces? {
        InstallTraces.ofThisApp(bundleID: "test") { [defaults] _ in defaults.stored }
    }

    @discardableResult
    private func launch(macLanguages: [String], previousExit: PreviousExit = .clean) -> PreviousExit {
        FirstLaunch.takeOver(
            traces: traces(),
            defaults: defaults,
            preferredLanguages: macLanguages,
        ) { previousExit }
    }

    private func settings() -> AppSettings {
        AppSettings(defaults: defaults, keychain: StandInKeychain().access, defaultOutputDir: dataDir)
    }

    // MARK: - New install

    func testANewInstallTakesTheLanguageOfTheMac() {
        launch(macLanguages: ["fr-CA", "de-AT"])
        let settings = settings()
        XCTAssertEqual(settings.whisperLanguage, "fr")
        XCTAssertEqual(settings.protocolLanguage, "French")
        XCTAssertEqual(settings.cohereLanguage, "fr", "a later switch of the engine keeps the language")
    }

    /// The next launch finds the traces of the first one, and the Mac may have
    /// been switched to another language since.
    func testTheLanguageStaysWhenTheMacChangesLater() {
        launch(macLanguages: ["fr-FR"])
        launch(macLanguages: ["es-ES"])
        XCTAssertEqual(settings().whisperLanguage, "fr")
        XCTAssertEqual(settings().protocolLanguage, "French")
    }

    func testANewInstallMakesNoNotesUntilAProviderIsChosen() {
        launch(macLanguages: ["en-US"])
        XCTAssertEqual(traces()?.isNewInstall, false, "the first launch leaves its own traces")
        XCTAssertEqual(settings().protocolProvider, .none)
        launch(macLanguages: ["en-US"])
        XCTAssertEqual(settings().protocolProvider, .none, "at the next launch, nothing chosen")

        settings().protocolProvider = .openAICompatible
        launch(macLanguages: ["en-US"])
        XCTAssertEqual(settings().protocolProvider, .openAICompatible)
    }

    func testANewInstallGetsTheWelcomeWindow() {
        launch(macLanguages: ["en-US"])
        XCTAssertTrue(FirstStartWindow(defaults: defaults) {}.opensAtLaunch)
    }

    /// Cut short after any one key, the next launch finds an existing install, and
    /// that one must not have the default provider.
    func testTheProviderIsStoredBeforeAnythingElse() {
        let recording = KeyOrderDefaults()
        _ = FirstLaunch.takeOver(
            traces: InstallTraces.ofThisApp(bundleID: "test") { _ in [:] },
            defaults: recording, preferredLanguages: ["fr-FR"],
        ) { .clean }
        XCTAssertEqual(recording.keys.first, "protocolProvider")
        XCTAssertEqual(recording.keys.count, 5, "test premise: everything a new install gets went through here")
    }

    // MARK: - Existing users

    func testAnExistingUserGetsNoWelcomeWindow() {
        defaults.set(true, forKey: "autoWatch")
        launch(macLanguages: ["en-US"])
        XCTAssertFalse(FirstStartWindow(defaults: defaults) {}.opensAtLaunch)
    }

    func testAUserWhoNeverStoredALanguageKeepsGerman() {
        defaults.set(true, forKey: "customVocabularyEnabled")
        launch(macLanguages: ["en-US"])
        XCTAssertNil(defaults.object(forKey: "whisperLanguage"))
        XCTAssertEqual(settings().whisperLanguage, "de")
        XCTAssertEqual(settings().protocolLanguage, "German")
    }

    /// Whoever never touched the setting may well make notes with the default.
    func testAUserWhoNeverChoseAProviderKeepsTheDefault() {
        defaults.set(true, forKey: "autoWatch")
        launch(macLanguages: ["en-US"])
        XCTAssertNil(defaults.object(forKey: "protocolProvider"))
        XCTAssertNotEqual(settings().protocolProvider, .none)
    }

    func testAStoredLanguageStays() {
        defaults.set("it", forKey: "whisperLanguage")
        launch(macLanguages: ["en-US"])
        XCTAssertEqual(settings().whisperLanguage, "it")
        XCTAssertEqual(settings().protocolLanguage, "German")
    }

    /// The preferences read as empty although they are not.
    func testAStoredLanguageStaysWithoutAnyTrace() {
        defaults.set("it", forKey: "whisperLanguage")
        _ = FirstLaunch.takeOver(
            traces: InstallTraces.ofThisApp(bundleID: "test") { _ in [:] },
            defaults: defaults, preferredLanguages: ["fr-FR"],
        ) { .clean }
        XCTAssertEqual(settings().whisperLanguage, "it")
        XCTAssertEqual(settings().protocolLanguage, "French")
    }

    func testAStoredProviderStaysWithoutAnyTrace() {
        defaults.set(ProtocolProvider.openAICompatible.rawValue, forKey: "protocolProvider")
        _ = FirstLaunch.takeOver(
            traces: InstallTraces.ofThisApp(bundleID: "test") { _ in [:] },
            defaults: defaults, preferredLanguages: ["fr-FR"],
        ) { .clean }
        XCTAssertEqual(settings().protocolProvider, .openAICompatible)
    }

    func testOutsideAnAppBundleNothingIsStored() {
        _ = FirstLaunch.takeOver(traces: nil, defaults: defaults, preferredLanguages: ["en-US"]) { .clean }
        XCTAssertNil(defaults.object(forKey: "whisperLanguage"))
        XCTAssertNil(defaults.object(forKey: "protocolProvider"))
    }

    func testThePreviousExitIsPassedOn() {
        let exit = PreviousExit.unclean(lastAlive: Date(timeIntervalSince1970: 1000))
        XCTAssertEqual(launch(macLanguages: ["en-US"], previousExit: exit), exit)
    }

    // MARK: - Which language

    private func languages(_ preferred: String...) -> [String] {
        let languages = InitialLanguages(preferredLanguages: preferred)
        return [languages.transcription, languages.notes]
    }

    func testRegionAndScriptDoNotMatter() {
        XCTAssertEqual(languages("en-AU"), ["en", "English"])
        XCTAssertEqual(languages("de-CH"), ["de", "German"])
        XCTAssertEqual(languages("pt-BR"), ["pt", "Portuguese"])
        XCTAssertEqual(languages("zh-Hant-TW"), ["zh", "Chinese"])
    }

    func testEachSettingFallsBackByItself() {
        XCTAssertEqual(languages("uk-UA"), ["uk", "English"], "transcribed, but not in the list for notes")
        XCTAssertEqual(languages("nb-NO", "sv-SE"), ["", "English"], "in neither; the second language does not step in")
        XCTAssertEqual(languages(), ["", "English"])
    }

    /// macOS calls it "fil", Whisper "tl".
    func testFilipinoGetsWhispersCode() {
        XCTAssertEqual(languages("fil-PH"), ["tl", "English"])
    }

    /// The name of a language comes from macOS and has to match the list.
    func testEveryNotesLanguageIsReachedFromItsCode() {
        let codes = PickerLanguages.whisperKit.map(\.code)
        XCTAssertEqual(
            Set(codes.map { InitialLanguages(preferredLanguages: [$0]).notes }), Set(AppSettings.protocolLanguages),
        )
    }
}

/// Keeps the order in which keys were stored.
private final class KeyOrderDefaults: InMemoryDefaults {
    private(set) var keys: [String] = []

    override func set(_ value: Any?, forKey defaultName: String) {
        keys.append(defaultName)
        super.set(value, forKey: defaultName)
    }
}
