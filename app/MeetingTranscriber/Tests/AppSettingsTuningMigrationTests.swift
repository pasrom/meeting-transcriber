@testable import Core
import Foundation
@testable import MeetingTranscriber
@testable import SpeechProcessing
import XCTest

/// Two diarization tuning defaults moved: the minimum segment duration from
/// 1.0 s to 0 s, `warmStartFa` from 0.07 to 0.1. These pin that both default
/// sources agree, that loading never stores a value, and how a value stored
/// before is treated.
///
/// The two tests of a moved value use `StaleAfterRemovalDefaults`: a real suite
/// can still return a removed value right after the removal (seen on a hosted
/// CI runner), so the test would depend on when `UserDefaults` catches up.
final class AppSettingsTuningMigrationTests: XCTestCase {
    /// The pipeline logs "defaults" only when the tuning built from fresh
    /// settings equals `OfflineDiarizerTuning.defaults`; the two default
    /// sources must agree.
    func testFreshSettingsTuningEqualsOfflineDiarizerTuningDefaults() {
        withScratchSuite { suite in
            let settings = AppSettings(defaults: suite)
            let tuning = OfflineDiarizerTuning(
                clusterThreshold: settings.clusterThreshold,
                warmStartFa: settings.warmStartFa,
                warmStartFb: settings.warmStartFb,
                minSegmentDurationSeconds: settings.minSegmentDurationSeconds,
                excludeOverlap: settings.excludeOverlap,
            )
            XCTAssertEqual(tuning, .defaults)
        }
    }

    /// Loading the settings must not store the minimum segment duration:
    /// a user who never touched it keeps reading the current default.
    func testInitDoesNotStoreMinSegmentDuration() {
        withScratchSuite { suite in
            _ = AppSettings(defaults: suite)
            XCTAssertNil(suite.object(forKey: "diarizerMinSegmentDuration"))
        }
    }

    /// 1.0 was the default until the minimum dropped to 0. Reset to defaults
    /// stored it, which cannot be told apart from a user picking 1.0, so a
    /// stored 1.0 is taken for the old default once and removed.
    func testStoredOldMinSegmentDefaultMovesToTheNewDefault() {
        withScratchSuite(StaleAfterRemovalDefaults.open) { suite in
            suite.set(1.0, forKey: "diarizerMinSegmentDuration")

            let migrated = AppSettings(defaults: suite)

            XCTAssertEqual(migrated.minSegmentDurationSeconds, 0.0)
            XCTAssertEqual(suite.removedKeys, ["diarizerMinSegmentDuration"])
            XCTAssertTrue(migrated.diarizerTuningIsAllDefaults)
        }
    }

    /// The migration runs once: 1.0 picked after it survives a relaunch,
    /// whatever was stored before the first launch (nothing, the old default
    /// 1.0, or another value), so the marker must be written on every path.
    func testMinSegmentOfOneChosenAfterTheMigrationIsKept() {
        let storedBefore: [(label: String, value: Double?)] = [("absent", nil), ("1.0", 1.0), ("2.5", 2.5)]
        for (label, value) in storedBefore {
            withScratchSuite { suite in
                if let value { suite.set(value, forKey: "diarizerMinSegmentDuration") }
                let first = AppSettings(defaults: suite)
                first.minSegmentDurationSeconds = 1.0
                waitUntilReadable(1.0, forKey: "diarizerMinSegmentDuration", in: suite)

                let relaunched = AppSettings(defaults: suite)

                XCTAssertEqual(relaunched.minSegmentDurationSeconds, 1.0, "stored before: \(label)")
                XCTAssertFalse(relaunched.diarizerTuningIsAllDefaults, "stored before: \(label)")
            }
        }
    }

    func testOtherStoredMinSegmentSurvivesTheMigration() {
        withScratchSuite { suite in
            suite.set(2.5, forKey: "diarizerMinSegmentDuration")

            let migrated = AppSettings(defaults: suite)

            XCTAssertEqual(migrated.minSegmentDurationSeconds, 2.5)
            XCTAssertEqual(suite.object(forKey: "diarizerMinSegmentDuration") as? Double, 2.5)
        }
    }

    // MARK: - warmStartFa, 0.07 until it moved to 0.1

    func testStoredOldWarmStartFaDefaultMovesToTheNewDefault() {
        withScratchSuite(StaleAfterRemovalDefaults.open) { suite in
            suite.set(0.07, forKey: "diarizerWarmStartFa")

            let migrated = AppSettings(defaults: suite)

            XCTAssertEqual(migrated.warmStartFa, 0.1)
            XCTAssertEqual(suite.removedKeys, ["diarizerWarmStartFa"])
            XCTAssertTrue(migrated.diarizerTuningIsAllDefaults)
        }
    }

    func testOldWarmStartFaDefaultChosenAfterTheMigrationIsKept() {
        withScratchSuite { suite in
            AppSettings(defaults: suite).warmStartFa = 0.07

            XCTAssertEqual(AppSettings(defaults: suite).warmStartFa, 0.07)
        }
    }

    func testOtherStoredWarmStartFaSurvivesTheMigration() {
        withScratchSuite { suite in
            suite.set(0.13, forKey: "diarizerWarmStartFa")

            XCTAssertEqual(AppSettings(defaults: suite).warmStartFa, 0.13)
        }
    }

    /// The key was written before, so a read right now may still return the
    /// earlier value. A real relaunch comes long after that.
    private func waitUntilReadable(_ value: Double, forKey key: String, in suite: UserDefaults) {
        let deadline = Date().addingTimeInterval(5)
        while suite.object(forKey: key) as? Double != value, Date() < deadline {
            usleep(10000)
        }
    }

    private func withScratchSuite(_ body: (UserDefaults) -> Void) {
        withScratchSuite(DefaultsSuite.open, body)
    }

    private func withScratchSuite<Suite: UserDefaults>(_ open: (String) -> Suite?, _ body: (Suite) -> Void) {
        let suiteName = "AppSettingsTuningMigrationTests-\(getpid())-\(UUID().uuidString)"
        guard let suite = open(suiteName) else {
            XCTFail("Could not create suite")
            return
        }
        defer { DefaultsSuite.remove(suiteName) }
        body(suite)
    }
}

/// A suite whose reads never see a removal, as a late `UserDefaults` read does
/// for a moment. It notes what was removed instead.
private final class StaleAfterRemovalDefaults: UserDefaults {
    private(set) var removedKeys: [String] = []

    static func open(_ name: String) -> StaleAfterRemovalDefaults? {
        StaleAfterRemovalDefaults(suiteName: DefaultsSuite.domain(name))
    }

    override func removeObject(forKey defaultName: String) {
        removedKeys.append(defaultName)
    }
}
