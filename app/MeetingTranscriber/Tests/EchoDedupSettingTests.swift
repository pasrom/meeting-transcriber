@testable import Core
@testable import MeetingTranscriber
@testable import SpeechProcessing
import XCTest

/// The stored switch behind transcript dedup; the control is in
/// `EchoRemovalSettingTests`.
@MainActor
final class EchoDedupSettingTests: XCTestCase {
    private func freshSettings() -> AppSettings {
        let name = "echo-dedup-\(UUID().uuidString)"
        let defaults = DefaultsSuite.open(name)!
        // swiftlint:disable:previous force_unwrapping
        addTeardownBlock { DefaultsSuite.remove(name) }
        return AppSettings(defaults: defaults)
    }

    /// Off by default until the repair has been watched working on a real
    /// recording. The thresholds it decides by come from a single one, and this
    /// feature already passed every gate once while doing nothing in the field
    /// — a default of on is what would hide that happening again. Pinned rather
    /// than left implicit, because the e2e lane now has to ask for the feature
    /// and would otherwise assert against whatever the default happens to be.
    func testDedupIsOffByDefault() {
        XCTAssertFalse(freshSettings().echoDedupEnabled)
    }

    func testTogglePersists() throws {
        let name = "echo-dedup-persist-\(UUID().uuidString)"
        addTeardownBlock { DefaultsSuite.remove(name) }
        let defaults = try XCTUnwrap(DefaultsSuite.open(name))
        let settings = AppSettings(defaults: defaults)
        settings.echoDedupEnabled = false
        XCTAssertFalse(AppSettings(defaults: defaults).echoDedupEnabled, "the choice has to survive a relaunch")
    }
}
