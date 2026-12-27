@testable import Core
import XCTest

final class InstallTracesTests: XCTestCase {
    private var domain = ""
    private var legacyDomain = ""

    override func setUp() {
        super.setUp()
        domain = "InstallTraces-\(getpid())-\(UUID().uuidString)"
        legacyDomain = "\(domain)-legacy"
    }

    override func tearDown() {
        DefaultsSuite.remove(domain)
        DefaultsSuite.remove(legacyDomain)
        super.tearDown()
    }

    private func store(_ value: Any, forKey key: String, in domain: String) {
        DefaultsSuite.open(domain)?.set(value, forKey: key)
    }

    private func traces(folders: [URL] = []) -> InstallTraces {
        InstallTraces(
            preferenceDomains: [DefaultsSuite.domain(domain), DefaultsSuite.domain(legacyDomain)], folders: folders,
        )
    }

    /// Also an app that was installed and never launched: nothing ran that could
    /// have left something.
    func testAMacWithoutAnyTraceIsANewInstall() throws {
        let missing = try makeTempDirectory(prefix: "install-traces").appendingPathComponent("MeetingTranscriber")
        XCTAssertTrue(traces(folders: [missing]).isNewInstall)
    }

    /// A user who never opened Settings has what a launch stores by itself.
    func testAKeyThatALaunchStoresByItselfMakesItExisting() {
        store("de", forKey: "cohereLanguage", in: domain)
        XCTAssertFalse(traces().isNewInstall)
    }

    /// All that a build which stored nothing at launch leaves is AppKit's.
    func testAKeyOfAppKitMakesItExisting() {
        store(412.0, forKey: "NSStatusItem Preferred Position Item-0", in: domain)
        XCTAssertFalse(traces().isNewInstall)
    }

    func testPreferencesUnderTheOldIdentifierMakeItExisting() {
        store(true, forKey: "autoWatch", in: legacyDomain)
        XCTAssertFalse(traces().isNewInstall)
    }

    /// Someone who deleted the preferences keeps the defaults they had.
    func testAFolderWithoutPreferencesMakesItExisting() throws {
        let missing = try makeTempDirectory(prefix: "install-traces").appendingPathComponent("Logs")
        XCTAssertFalse(try traces(folders: [missing, makeTempDirectory(prefix: "install-traces")]).isNewInstall)
    }

    func testTheAppLooksUnderBothIdentifiersAndInEveryFolderItEverUsed() throws {
        let traces = try XCTUnwrap(InstallTraces.ofThisApp(bundleID: "app.meetingtranscriber"))
        XCTAssertEqual(traces.preferenceDomains, ["app.meetingtranscriber", "com.meetingtranscriber.app"])
        XCTAssertEqual(traces.folders, [AppPaths.dataDir, AppPaths.legacyIpcDir, AppPaths.logsDir])
    }

    /// Asking must not leave a trace, or the next launch finds it.
    func testAskingCreatesNothing() throws {
        let missing = try makeTempDirectory(prefix: "install-traces").appendingPathComponent("MeetingTranscriber")
        XCTAssertTrue(traces(folders: [missing]).isNewInstall)
        XCTAssertTrue(traces(folders: [missing]).isNewInstall)
    }

    func testOutsideAnAppBundleThereIsNothingToTellBy() {
        XCTAssertNil(InstallTraces.ofThisApp(bundleID: nil))
    }
}
