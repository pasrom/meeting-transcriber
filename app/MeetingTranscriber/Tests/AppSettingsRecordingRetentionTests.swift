@testable import Core
@testable import MeetingTranscriber
@testable import SpeechProcessing
import XCTest

/// The two recording retention settings: defaults, clamping and persistence,
/// against a throwaway defaults suite.
final class AppSettingsRecordingRetentionTests: XCTestCase {
    // swiftlint:disable implicitly_unwrapped_optional
    private var defaults: UserDefaults!
    private var suiteName: String!
    private var apiKeyAccount: String!
    // swiftlint:enable implicitly_unwrapped_optional

    override func setUp() {
        super.setUp()
        suiteName = "AppSettingsRecordingRetentionTests-\(getpid())-\(UUID().uuidString)"
        apiKeyAccount = "\(suiteName ?? "")-openAI"
        defaults = DefaultsSuite.open(suiteName)
    }

    override func tearDown() {
        DefaultsSuite.remove(suiteName)
        KeychainHelper.delete(key: apiKeyAccount)
        defaults = nil
        super.tearDown()
    }

    private func makeSettings() -> AppSettings {
        AppSettings(defaults: defaults, apiKeyAccount: apiKeyAccount)
    }

    /// Off by default, so nothing changes for anyone who does not opt in.
    func testDefaultsToOffAndThirtyDays() {
        let settings = makeSettings()
        XCTAssertFalse(settings.recordingRetentionEnabled)
        XCTAssertEqual(settings.recordingRetentionDays, 30)
    }

    func testDaysAreClampedToZero() {
        let settings = makeSettings()
        settings.recordingRetentionDays = -3
        XCTAssertEqual(settings.recordingRetentionDays, 0)
    }

    /// A negative count written outside the app reads as zero too.
    func testAStoredNegativeCountReadsAsZero() {
        defaults.set(-3, forKey: "recordingRetentionDays")
        XCTAssertEqual(makeSettings().recordingRetentionDays, 0)
    }

    func testCompressDefaultsOffAndPersists() {
        XCTAssertFalse(makeSettings().compressKeptRecordings)
        makeSettings().compressKeptRecordings = true
        XCTAssertTrue(makeSettings().compressKeptRecordings)
    }

    func testKeepCombinedRecordingDefaultsOnAndPersists() {
        XCTAssertTrue(makeSettings().keepCombinedRecording)
        makeSettings().keepCombinedRecording = false
        XCTAssertFalse(makeSettings().keepCombinedRecording)
    }

    func testBothPersistAcrossInstances() {
        let settings = makeSettings()
        settings.recordingRetentionEnabled = true
        settings.recordingRetentionDays = 7

        let reloaded = makeSettings()
        XCTAssertTrue(reloaded.recordingRetentionEnabled)
        XCTAssertEqual(reloaded.recordingRetentionDays, 7)
    }

    // MARK: - Storage limit

    private let warning = RecordingStorageWarning(
        since: Date(timeIntervalSince1970: 42), limitBytes: 1_000_000_000, root: "/out",
    )

    func testStorageLimitDefaultsToOffAndTenGigabytes() {
        let settings = makeSettings()
        XCTAssertFalse(settings.recordingStorageLimitEnabled)
        XCTAssertEqual(settings.recordingStorageLimitGB, 10)
    }

    func testStorageLimitIsClampedToOneGigabyte() {
        defaults = InMemoryDefaults()
        let settings = makeSettings()
        settings.recordingStorageLimitGB = 0
        XCTAssertEqual(settings.recordingStorageLimitGB, 1)
        defaults.set(-5, forKey: "recordingStorageLimitGB")
        XCTAssertEqual(makeSettings().recordingStorageLimitGB, 1)
    }

    /// Off forgets the warning at once, so switching on again starts a new
    /// grace period instead of deleting on the spot.
    func testSwitchingTheStorageLimitOffForgetsTheWarning() {
        defaults = InMemoryDefaults()
        let settings = makeSettings()
        settings.recordingStorageLimitEnabled = true
        settings.recordingStorageAlarm.save(warning)

        settings.recordingStorageLimitEnabled = false

        XCTAssertNil(settings.recordingStorageAlarm.load())
    }

    func testStorageLimitPersistsAcrossInstances() {
        let settings = makeSettings()
        settings.recordingStorageLimitEnabled = true
        settings.recordingStorageLimitGB = 25
        settings.recordingStorageAlarm.save(warning)

        let reloaded = makeSettings()
        XCTAssertTrue(reloaded.recordingStorageLimitEnabled)
        XCTAssertEqual(reloaded.recordingStorageLimitGB, 25)
        XCTAssertEqual(reloaded.recordingStorageAlarm.load(), warning)
    }
}
