@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline
@testable import SpeechProcessing
import ViewInspector
import XCTest

/// The Offline speaker range in Settings: how it is stored, how the old exact
/// count migrates, and the Settings → Speakers menus that write it.
@MainActor
final class SpeakerRangeSettingsTests: XCTestCase {
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var defaults: UserDefaults!
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var testSuiteName: String!

    override func setUp() async throws {
        try await super.setUp()
        testSuiteName = "SpeakerRangeSettingsTests-\(getpid())-\(UUID().uuidString)"
        guard let suite = DefaultsSuite.open(testSuiteName) else {
            XCTFail("Could not create test UserDefaults suite")
            return
        }
        defaults = suite
    }

    override func tearDown() async throws {
        if let testSuiteName { DefaultsSuite.remove(testSuiteName) }
        defaults = nil
        testSuiteName = nil
        try await super.tearDown()
    }

    /// A fresh instance over the same suite, as a relaunch reads it.
    private func makeSettings() -> AppSettings {
        AppSettings(defaults: defaults)
    }

    private func makeSpeakers(settings: AppSettings) -> SpeakersSettingsView {
        SpeakersSettingsView(
            settings: settings,
            recognitionStatsLog: RecognitionStatsLog(),
            stageTimingLog: StageTimingLog(),
            enrollmentDiarizerFactory: nil,
            namingDialogActive: false,
            pipelineBusy: false,
        )
    }

    // MARK: - Storage and migration

    func testSpeakerRangePersistsBothBounds() {
        let settings = makeSettings()
        settings.speakerRange = SpeakerCountRange(min: 12, max: 16)
        XCTAssertEqual(defaults.object(forKey: "minSpeakers") as? Int, 12)
        XCTAssertEqual(defaults.object(forKey: "maxSpeakers") as? Int, 16)
        XCTAssertEqual(makeSettings().speakerRange, SpeakerCountRange(min: 12, max: 16))
    }

    /// An unset bound is stored as 0, so a range set back to Auto is still a
    /// stored range and the legacy count cannot come back on the next launch.
    func testAutoRangePersistsAsZeroesAndHidesTheLegacyCount() {
        defaults.set(4, forKey: "numSpeakers")
        let settings = makeSettings()
        settings.speakerRange = .auto
        XCTAssertEqual(defaults.object(forKey: "minSpeakers") as? Int, 0)
        XCTAssertEqual(defaults.object(forKey: "maxSpeakers") as? Int, 0)
        XCTAssertEqual(makeSettings().speakerRange, .auto)
    }

    /// The exact count an earlier version stored becomes an exact range.
    func testLegacyExactCountMigratesToAnExactRange() {
        defaults.set(5, forKey: "numSpeakers")
        XCTAssertEqual(makeSettings().speakerRange, .exactly(5))
    }

    func testLegacyAutoStaysAuto() {
        defaults.set(0, forKey: "numSpeakers")
        XCTAssertEqual(makeSettings().speakerRange, .auto)
    }

    /// A bound above Offline's cap, written by hand or by a script, is lowered
    /// to it on load, so the menu can show it and the run asks for what the
    /// menu shows.
    func testStoredBoundsAboveTheCapAreLoweredOnLoad() {
        defaults.set(25, forKey: "maxSpeakers")
        defaults.set(30, forKey: "minSpeakers")
        XCTAssertEqual(makeSettings().speakerRange, .exactly(DiarizerMode.offline.speakerCap))
        defaults.removeObject(forKey: "minSpeakers")
        defaults.removeObject(forKey: "maxSpeakers")
        defaults.set(25, forKey: "numSpeakers")
        XCTAssertEqual(makeSettings().speakerRange, .exactly(DiarizerMode.offline.speakerCap))
    }

    /// Once a range is stored the legacy key is ignored, and it is left in
    /// place for a downgrade.
    func testStoredRangeWinsOverTheLegacyCount() {
        defaults.set(5, forKey: "numSpeakers")
        defaults.set(3, forKey: "minSpeakers")
        XCTAssertEqual(makeSettings().speakerRange, SpeakerCountRange(min: 3, max: nil))
        XCTAssertEqual(defaults.object(forKey: "numSpeakers") as? Int, 5)
    }

    // MARK: - Settings → Speakers menus

    private func pick(_ value: Int?, in identifier: String, of view: SpeakersSettingsView) throws {
        try view.inspect()
            .find(viewWithAccessibilityIdentifier: identifier)
            .find(ViewType.Picker.self)
            .select(value: value)
    }

    /// Wiring: each bound's menu writes its own bound into the settings.
    func testMinimumSpeakersPickerWritesTheLowerBound() throws {
        let settings = makeSettings()
        settings.diarize = true
        settings.speakerRange = SpeakerCountRange(min: 12, max: 16)
        try pick(9, in: A11yID.minSpeakersPicker, of: makeSpeakers(settings: settings))
        XCTAssertEqual(settings.speakerRange, SpeakerCountRange(min: 9, max: 16))
    }

    func testMaximumSpeakersPickerWritesTheUpperBound() throws {
        let settings = makeSettings()
        settings.diarize = true
        settings.speakerRange = SpeakerCountRange(min: 12, max: 16)
        try pick(18, in: A11yID.maxSpeakersPicker, of: makeSpeakers(settings: settings))
        XCTAssertEqual(settings.speakerRange, SpeakerCountRange(min: 12, max: 18))
    }

    /// The case the old steppers broke: the maximum's first step up from
    /// "Any" was 1, which dragged a minimum of 10 down to 1. A pick is one
    /// value, so 10 then 14 is 10...14.
    func testPickingMinimumThenMaximumKeepsBoth() throws {
        let settings = makeSettings()
        settings.diarize = true
        let view = makeSpeakers(settings: settings)
        try pick(10, in: A11yID.minSpeakersPicker, of: view)
        try pick(14, in: A11yID.maxSpeakersPicker, of: view)
        XCTAssertEqual(settings.speakerRange, SpeakerCountRange(min: 10, max: 14))
    }

    /// The coupling stays for explicit picks: a maximum below the minimum
    /// lowers the minimum, a minimum above the maximum raises the maximum.
    func testPickingPastTheOtherBoundMovesIt() throws {
        let settings = makeSettings()
        settings.diarize = true
        settings.speakerRange = SpeakerCountRange(min: 10, max: 14)
        let view = makeSpeakers(settings: settings)
        try pick(6, in: A11yID.maxSpeakersPicker, of: view)
        XCTAssertEqual(settings.speakerRange, .exactly(6))
        try pick(12, in: A11yID.minSpeakersPicker, of: view)
        XCTAssertEqual(settings.speakerRange, .exactly(12))
    }

    func testPickingAnyClearsTheBound() throws {
        let settings = makeSettings()
        settings.diarize = true
        settings.speakerRange = SpeakerCountRange(min: 10, max: 14)
        try pick(nil, in: A11yID.maxSpeakersPicker, of: makeSpeakers(settings: settings))
        XCTAssertEqual(settings.speakerRange, SpeakerCountRange(min: 10, max: nil))
    }

    /// The range is Offline-only: Sortformer and Nemotron 3 ignore it, so
    /// their Settings show no menus, and a look at them leaves the stored
    /// range alone for when Offline is picked again.
    func testOtherModesHideTheMenusAndKeepTheStoredRange() throws {
        let settings = makeSettings()
        settings.diarize = true
        settings.speakerRange = SpeakerCountRange(min: 3, max: 14)
        for mode in [DiarizerMode.sortformer, .nemotron] {
            settings.diarizerMode = mode
            let body = try makeSpeakers(settings: settings).inspect()
            XCTAssertThrowsError(try body.find(viewWithAccessibilityIdentifier: A11yID.minSpeakersPicker))
            XCTAssertThrowsError(try body.find(viewWithAccessibilityIdentifier: A11yID.maxSpeakersPicker))
        }
        settings.diarizerMode = .offline
        XCTAssertNoThrow(
            try makeSpeakers(settings: settings).inspect()
                .find(viewWithAccessibilityIdentifier: A11yID.minSpeakersPicker),
        )
        XCTAssertEqual(settings.speakerRange, SpeakerCountRange(min: 3, max: 14))
    }

    /// Nothing rewrites the range when the mode changes: a clamp to the new
    /// mode's cap turned a stored 3...14 into 3...4 after a look at
    /// Sortformer, and switching back kept 3...4.
    func testAModeChangeDoesNotRewriteTheRange() throws {
        let settings = makeSettings()
        settings.diarize = true
        settings.speakerRange = SpeakerCountRange(min: 3, max: 14)
        let modePicker = try makeSpeakers(settings: settings).inspect()
            .find(ViewType.Picker.self) { try $0.labelView().text().string() == "Diarizer" }
        XCTAssertThrowsError(
            try modePicker.callOnChange(oldValue: DiarizerMode.offline, newValue: DiarizerMode.sortformer),
            "the mode picker must not carry a handler that rewrites the range",
        )
        settings.diarizerMode = .sortformer
        settings.diarizerMode = .offline
        XCTAssertEqual(settings.speakerRange, SpeakerCountRange(min: 3, max: 14))
    }

    /// Each menu offers "Any" and every count up to Offline's cap.
    func testBoundMenusOfferAnyAndEachCountUpToTheCap() throws {
        let settings = makeSettings()
        settings.diarize = true
        let picker = try makeSpeakers(settings: settings).inspect()
            .find(viewWithAccessibilityIdentifier: A11yID.minSpeakersPicker)
            .find(ViewType.Picker.self)
        XCTAssertNoThrow(try picker.find(text: "Any"))
        XCTAssertNoThrow(try picker.find(text: "1"))
        XCTAssertNoThrow(try picker.find(text: String(DiarizerMode.offline.speakerCap)))
        XCTAssertThrowsError(try picker.find(text: String(DiarizerMode.offline.speakerCap + 1)))
    }
}
