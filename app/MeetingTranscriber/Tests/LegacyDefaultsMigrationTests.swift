@testable import Core
@testable import MeetingTranscriber
import XCTest

/// The bundle identifier moved from `com.meetingtranscriber.app` to
/// `app.meetingtranscriber`, and UserDefaults is scoped per identifier — so
/// without this migration every existing user silently loses every setting on
/// the update. The decision of *what* to copy is the part worth testing; the
/// read/write of the two domains is a thin wrapper around Foundation.
final class LegacyDefaultsMigrationTests: XCTestCase {
    func testCopiesLegacyKeys() {
        let plan = LegacyDefaultsMigration.plan(
            legacy: ["whisperLanguage": "de", "autoWatch": true],
            existing: [],
        )
        XCTAssertEqual(plan["whisperLanguage"] as? String, "de")
        XCTAssertEqual(plan["autoWatch"] as? Bool, true)
    }

    /// A value the user already set under the new identifier is the newer
    /// intent and must win — otherwise a stale legacy plist would keep
    /// overwriting it.
    func testKeysAlreadySetUnderTheNewIdentifierAreNotOverwritten() {
        let plan = LegacyDefaultsMigration.plan(
            legacy: ["whisperLanguage": "de", "autoWatch": true],
            existing: ["whisperLanguage"],
        )
        XCTAssertNil(plan["whisperLanguage"])
        XCTAssertEqual(plan["autoWatch"] as? Bool, true)
    }

    /// The marker itself lives in the legacy domain too once a user has run a
    /// migrated build and then an older one; copying it across would mark the
    /// new domain as migrated without having copied anything.
    func testTheMigrationMarkerIsNeverCopied() {
        let plan = LegacyDefaultsMigration.plan(
            legacy: [LegacyDefaultsMigration.markerKey: true, "autoWatch": true],
            existing: [],
        )
        XCTAssertNil(plan[LegacyDefaultsMigration.markerKey])
        XCTAssertEqual(plan["autoWatch"] as? Bool, true)
    }

    // MARK: - which legacy domain belongs to which identifier

    /// The release build reads the release domain, and the dev build reads the
    /// dev one. A single hardcoded legacy domain made the dev build inherit the
    /// *release* user's settings on first launch, which defeats the separate
    /// identity the dev build exists for.
    func testEachIdentifierMapsToItsOwnLegacyDomain() {
        XCTAssertEqual(
            LegacyDefaultsMigration.legacyDomain(for: "app.meetingtranscriber"),
            "com.meetingtranscriber.app",
        )
        XCTAssertEqual(
            LegacyDefaultsMigration.legacyDomain(for: "app.meetingtranscriber.dev"),
            "com.meetingtranscriber.dev",
        )
    }

    /// An identifier we never shipped under has nothing to carry over, and
    /// guessing a domain for it could only import a stranger's settings.
    func testUnknownIdentifierHasNoLegacyDomain() {
        XCTAssertNil(LegacyDefaultsMigration.legacyDomain(for: "com.example.other"))
    }

    // MARK: - container redirect

    /// When a container exists for a bundle identifier, macOS redirects the
    /// app's UserDefaults reads into it — even for a binary that is not
    /// sandboxed. So the values the old app actually saw may live in the
    /// container plist rather than the standard one, and the container has to
    /// win where both define a key. Reading only the standard domain would
    /// migrate stale values, or none, without any sign that it happened.
    func testContainerValuesWinOverTheStandardDomain() {
        let merged = LegacyDefaultsMigration.mergedLegacy(
            standard: ["whisperLanguage": "de", "autoWatch": false],
            container: ["whisperLanguage": "en"],
        )
        XCTAssertEqual(merged["whisperLanguage"] as? String, "en")
        XCTAssertEqual(merged["autoWatch"] as? Bool, false)
    }

    /// The common case: no container, so nothing to merge.
    func testStandardDomainSurvivesWithoutAContainer() {
        let merged = LegacyDefaultsMigration.mergedLegacy(
            standard: ["whisperLanguage": "de"],
            container: [:],
        )
        XCTAssertEqual(merged["whisperLanguage"] as? String, "de")
    }

    func testContainerOnlyKeysAreCarriedOver() {
        let merged = LegacyDefaultsMigration.mergedLegacy(
            standard: [:],
            container: ["micName": "Me"],
        )
        XCTAssertEqual(merged["micName"] as? String, "Me")
    }

    // MARK: - end to end against real defaults domains

    func testRunCopiesAcrossDomainsAndIsIdempotent() throws {
        let legacyName = "LegacyDefaultsMigrationTests-legacy-\(UUID().uuidString)"
        let legacy = try XCTUnwrap(DefaultsSuite.open(legacyName))
        let current = InMemoryDefaults()
        defer { DefaultsSuite.remove(legacyName) }
        legacy.set("de", forKey: "whisperLanguage")
        legacy.set(true, forKey: "autoWatch")

        LegacyDefaultsMigration.run(into: current, legacyDomain: DefaultsSuite.domain(legacyName))
        XCTAssertEqual(current.string(forKey: "whisperLanguage"), "de")
        XCTAssertTrue(current.bool(forKey: "autoWatch"))
        XCTAssertTrue(current.bool(forKey: LegacyDefaultsMigration.markerKey))

        // Second run must be inert even though the legacy domain still exists:
        // the user's later choice under the new identifier has to survive.
        current.set("en", forKey: "whisperLanguage")
        LegacyDefaultsMigration.run(into: current, legacyDomain: DefaultsSuite.domain(legacyName))
        XCTAssertEqual(current.string(forKey: "whisperLanguage"), "en")
    }

    // MARK: - carried over once only

    private func oldDomain(_ values: [String: Any]) throws -> String {
        let name = "LegacyDefaultsMigrationTests-old-\(UUID().uuidString)"
        let suite = try XCTUnwrap(DefaultsSuite.open(name))
        addTeardownBlock { DefaultsSuite.remove(name) }
        for (key, value) in values {
            suite.set(value, forKey: key)
        }
        return DefaultsSuite.domain(name)
    }

    /// The user has chosen another provider since; deleting the current
    /// preferences must not bring the old one back.
    func testSettingsCarriedOverDoNotComeBackOnceTheCurrentOnesAreGone() throws {
        let old = try oldDomain(["protocolProvider": "openAICompatible"])
        LegacyDefaultsMigration.run(into: InMemoryDefaults(), legacyDomain: old)

        XCTAssertTrue(LegacyDefaultsMigration.legacyPreferences(in: old).isEmpty)
        let emptied = InMemoryDefaults()
        LegacyDefaultsMigration.run(into: emptied, legacyDomain: old)
        XCTAssertNil(emptied.object(forKey: "protocolProvider"))
    }

    /// Carried over by a build that did not mark the old domain.
    func testALaterLaunchMarksADomainCarriedOverLongAgo() throws {
        let old = try oldDomain(["autoWatch": true])
        let current = InMemoryDefaults()
        current.set(true, forKey: LegacyDefaultsMigration.markerKey)
        XCTAssertFalse(LegacyDefaultsMigration.legacyPreferences(in: old).isEmpty, "test premise")

        LegacyDefaultsMigration.run(into: current, legacyDomain: old)

        XCTAssertTrue(LegacyDefaultsMigration.legacyPreferences(in: old).isEmpty)
        XCTAssertNil(current.object(forKey: "autoWatch"), "nothing is carried over a second time")
    }

    /// The container is another app's and is not written, so the mark beside it
    /// has to stand for it.
    func testTheMarkStandsForTheContainerToo() throws {
        let container: (String) -> [String: Any] = { _ in ["protocolProvider": "openAICompatible"] }
        let old = try oldDomain(["autoWatch": true])
        XCTAssertEqual(LegacyDefaultsMigration.legacyPreferences(in: old, container: container).count, 2)

        LegacyDefaultsMigration.run(into: InMemoryDefaults(), legacyDomain: old)

        XCTAssertTrue(LegacyDefaultsMigration.legacyPreferences(in: old, container: container).isEmpty)
    }

    /// Somebody may go back to the old build, which reads them.
    func testMarkingKeepsEveryOldValue() throws {
        let values = ["protocolProvider": "openAICompatible", "whisperLanguage": "it"]
        let carriedOver = InMemoryDefaults()
        carriedOver.set(true, forKey: LegacyDefaultsMigration.markerKey)
        for current in [InMemoryDefaults(), carriedOver] {
            let old = try oldDomain(values)
            LegacyDefaultsMigration.run(into: current, legacyDomain: old)
            var stored = try XCTUnwrap(UserDefaults.standard.persistentDomain(forName: old))
            XCTAssertNotNil(stored.removeValue(forKey: LegacyDefaultsMigration.consumedKey), "test premise: marked")
            XCTAssertEqual(stored as? [String: String], values)
        }
    }

    /// No test makes the production settings, which are this Mac's, so the call is
    /// pinned on the source.
    func testTheAppCarriesOverBeforeItReadsItsSettings() throws {
        let source = try appSourceText("App/AppState.swift")
        let run = try XCTUnwrap(source.range(of: "\n        LegacyDefaultsMigration.run(into: .standard)\n"))
        let settings = try XCTUnwrap(source.range(of: "\n        let settings = AppSettings()\n"))
        XCTAssertLessThan(run.lowerBound, settings.lowerBound)
        XCTAssertTrue(source.contains("settings: AppSettings = AppState.makeDefaultSettings(),"))
    }

    func testANewUserGetsNoPreferencesUnderTheOldIdentifier() throws {
        let old = try oldDomain([:])
        let current = InMemoryDefaults()
        LegacyDefaultsMigration.run(into: current, legacyDomain: old)
        LegacyDefaultsMigration.run(into: current, legacyDomain: old)
        XCTAssertTrue((UserDefaults.standard.persistentDomain(forName: old) ?? [:]).isEmpty)
    }
}
