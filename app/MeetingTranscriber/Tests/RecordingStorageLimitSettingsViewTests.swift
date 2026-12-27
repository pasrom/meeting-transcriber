@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline
@testable import SpeechProcessing
import ViewInspector
import XCTest

/// The storage-limit controls in Settings → Recordings write back to the settings.
@MainActor
final class RecordingStorageLimitSettingsViewTests: XCTestCase {
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var suiteName: String!

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "RecordingStorageLimitSettingsViewTests-\(getpid())-\(UUID().uuidString)"
    }

    override func tearDown() async throws {
        DefaultsSuite.remove(suiteName)
        suiteName = nil
        try await super.tearDown()
    }

    private func makeSettings() throws -> AppSettings {
        try AppSettings(defaults: XCTUnwrap(DefaultsSuite.open(suiteName)))
    }

    func testToggleWritesBackToSettings() throws {
        let settings = try makeSettings()
        settings.recordingStorageLimitEnabled = false
        let view = RecordingsSettingsView(settings: settings)

        let toggle = try view.inspect()
            .find(viewWithAccessibilityIdentifier: A11yID.recordingStorageLimitToggle)
            .find(ViewType.Toggle.self)
        try toggle.tap()

        XCTAssertTrue(settings.recordingStorageLimitEnabled)
    }

    func testStepperWritesBackToSettings() throws {
        let settings = try makeSettings()
        settings.recordingStorageLimitEnabled = true
        settings.recordingStorageLimitGB = 10
        let view = RecordingsSettingsView(settings: settings)

        try view.inspect()
            .find(viewWithAccessibilityIdentifier: A11yID.recordingStorageLimitStepper)
            .find(ViewType.Stepper.self)
            .increment()

        XCTAssertEqual(settings.recordingStorageLimitGB, 11)
    }

    func testStatusIsShownOnlyWhileTheLimitIsOn() throws {
        let settings = try makeSettings()
        settings.recordingStorageLimitEnabled = true
        settings.recordingStorageStatus = RecordingStorageStatus(totalBytes: 2_000_000_000, keptBytes: 0, warning: nil)

        let status = try RecordingsSettingsView(settings: settings).inspect()
            .find(viewWithAccessibilityIdentifier: A11yID.recordingStorageStatus)
        XCTAssertEqual(try status.find(ViewType.Text.self).string(), "Recordings use 2 GB.")

        settings.recordingStorageLimitEnabled = false
        XCTAssertThrowsError(
            try RecordingsSettingsView(settings: settings).inspect()
                .find(viewWithAccessibilityIdentifier: A11yID.recordingStorageStatus),
        )
    }

    /// A chosen folder that is gone for good would otherwise fill the disk
    /// without a word, as neither rule deletes anything meanwhile.
    func testSettingsSaysThatNothingIsDeletedWhileTheChosenFolderIsAway() throws {
        let settings = try makeSettings()
        func note() -> String? {
            try? RecordingsSettingsView(settings: settings).inspect()
                .find(viewWithAccessibilityIdentifier: A11yID.recordingRetentionPausedNote).text().string()
        }
        for (byAge, bySize) in [(true, false), (false, true)] {
            settings.recordingRetentionEnabled = byAge
            settings.recordingStorageLimitEnabled = bySize
            settings.customOutputDirBookmark = nil
            XCTAssertNil(note(), "the default folder by choice")
            settings.customOutputDirBookmark = Data([0xDE, 0xAD, 0xBE, 0xEF]) // never resolves
            XCTAssertEqual(note()?.contains("old recordings are not deleted right now"), true, "by age: \(byAge)")
        }
        settings.recordingStorageLimitEnabled = false
        XCTAssertNil(note(), "nothing would be deleted anyway")
    }

    /// The queue can still be on the default folder once the chosen one is back.
    func testThePaneSaysSoAsLongAsThePipelineDeletesNothing() throws {
        let settings = try makeSettings()
        settings.recordingRetentionEnabled = true
        for isOnStandIn in [true, false] {
            let view = SettingsView(
                settings: settings, navigator: SettingsNavigator(), whisperKitEngine: WhisperKitEngine(), parakeetEngine: ParakeetEngine(),
                cohereEngine: CohereEngine(), recognitionStatsLog: RecognitionStatsLog(), stageTimingLog: StageTimingLog(),
                recordingsDeleted: { _ in nil }, recordingsDeletedByFolder: { _ in nil }, queueIsOnStandIn: { isOnStandIn },
            )
            let note = try? view.detailView(for: .recordings).inspect()
                .find(viewWithAccessibilityIdentifier: A11yID.recordingRetentionPausedNote)
            XCTAssertEqual(note != nil, isOnStandIn)
        }
    }

    /// The view words the pending deletion against the current time.
    func testStatusSaysDeletingOnceTheDeleteTimeHasPassed() throws {
        let settings = try makeSettings()
        settings.recordingStorageLimitEnabled = true
        let warning = RecordingStorageWarning(since: Date().addingTimeInterval(-7 * 86400), limitBytes: 1, root: nil)
        settings.recordingStorageStatus = RecordingStorageStatus(totalBytes: 2_000_000_000, keptBytes: 0, warning: warning)

        let texts = try RecordingsSettingsView(settings: settings).inspect()
            .find(viewWithAccessibilityIdentifier: A11yID.recordingStorageStatus)
            .findAll(ViewType.Text.self).map { try $0.string() }
        XCTAssertTrue(texts.contains { $0.contains("are being deleted") }, "\(texts)")
    }
}
