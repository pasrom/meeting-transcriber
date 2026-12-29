@testable import Core
import XCTest

/// Reads real domains as the app does, under scratch names: a test reads none of
/// this Mac's preferences.
final class InstallTracesTests: XCTestCase {
    private func domain(_ values: [String: Any]) throws -> String {
        let name = "InstallTracesTests-\(UUID().uuidString)"
        let suite = try XCTUnwrap(DefaultsSuite.open(name))
        addTeardownBlock { DefaultsSuite.remove(name) }
        for (key, value) in values {
            suite.set(value, forKey: key)
        }
        return DefaultsSuite.domain(name)
    }

    private func isNew(current: [String: Any] = [:], old: [String: Any] = [:]) throws -> Bool {
        let oldDomain = try domain(old)
        let legacyDomain: (String) -> String? = { _ in oldDomain }
        return try XCTUnwrap(InstallTraces.ofThisApp(bundleID: domain(current), legacyDomain: legacyDomain)).isNewInstall
    }

    /// Also an app that was installed and never launched, and one whose data is
    /// there without its preferences: `SettingsGoneLaunchTests`.
    func testAMacWithoutPreferencesIsANewInstall() throws {
        XCTAssertTrue(try isNew())
    }

    /// A user who never opened Settings has what a launch stores by itself.
    func testAKeyThatALaunchStoresByItselfMakesItExisting() throws {
        XCTAssertFalse(try isNew(current: [LegacyDefaultsMigration.markerKey: true]))
    }

    /// Before 0.6.0 a launch stored nothing of the app's own.
    func testThePositionOfTheIconOrAWindowMakesItExisting() throws {
        XCTAssertFalse(try isNew(old: ["NSStatusItem Preferred Position Item-0": 412.0]))
        XCTAssertFalse(try isNew(old: ["NSWindow Frame settings": "0 0 800 600 0 0 1920 1080 "]))
    }

    /// Set in System Settings for an app that never ran.
    func testWhatMacOSStoresByItselfDoesNotMakeItExisting() throws {
        let byMacOS: [String: Any] = ["AppleLanguages": ["en"], "NSUserKeyEquivalents": ["Quit": "@q"]]
        XCTAssertTrue(try isNew(current: byMacOS, old: byMacOS))
        XCTAssertFalse(try isNew(current: byMacOS.merging(["autoWatch": true]) { $1 }))
    }

    func testPreferencesUnderTheOldIdentifierMakeItExisting() throws {
        XCTAssertFalse(try isNew(old: ["autoWatch": true]))
    }

    /// The old domain may be in a container, and macOS can ask the user about reading
    /// that: at every launch, since a user without an old domain has no mark either.
    func testForAnExistingUserTheOldDomainIsNotLookedAt() throws {
        let current = try domain(["autoWatch": true])
        var asked: [String] = []
        let legacyDomain: (String) -> String? = { bundleID in
            asked.append(bundleID)
            return nil
        }
        XCTAssertEqual(InstallTraces.ofThisApp(bundleID: current, legacyDomain: legacyDomain)?.isNewInstall, false)
        XCTAssertEqual(asked, [])
        _ = try InstallTraces.ofThisApp(bundleID: domain([:]), legacyDomain: legacyDomain)
        XCTAssertEqual(asked.count, 1, "test premise: the look goes through here")
    }

    /// The real names, on the source: a test that asked with them would read this
    /// Mac's preferences.
    func testTheAppAsksWithItsOwnIdentifiers() throws {
        let source = try appSourceText("Core/InstallTraces.swift")
        XCTAssertTrue(source.contains("bundleID: String? = Bundle.main.bundleIdentifier,"))
        XCTAssertTrue(source.contains("legacyDomain: (String) -> String? = LegacyDefaultsMigration.legacyDomain(for:),"))
    }

    func testOutsideAnAppBundleThereIsNothingToTellBy() {
        XCTAssertNil(InstallTraces.ofThisApp(bundleID: nil))
    }
}
