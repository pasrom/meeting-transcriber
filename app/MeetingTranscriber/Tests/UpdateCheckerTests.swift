@testable import Core
@testable import MeetingTranscriber
import os
@testable import SpeechProcessing
import XCTest

// MARK: - Mock Provider

final class MockUpdateProvider: UpdateProviding, @unchecked Sendable {
    var latestReleaseResult: Result<ReleaseInfo, any Error> = .failure(UpdateCheckerError.networkError("not configured"))
    var allReleasesResult: Result<[ReleaseInfo], any Error> = .failure(UpdateCheckerError.networkError("not configured"))
    /// Locked: without the deduplication under test, two checks call
    /// `latestRelease` concurrently.
    var latestReleaseCallCount: Int {
        latestReleaseCalls.withLock(\.self)
    }

    private let latestReleaseCalls = OSAllocatedUnfairLock(initialState: 0)
    var allReleasesCalled = false
    var delay: Duration?

    func latestRelease() async throws -> ReleaseInfo {
        latestReleaseCalls.withLock { $0 += 1 }
        if let delay { try? await Task.sleep(for: delay) }
        return try latestReleaseResult.get()
    }

    func allReleases() async throws -> [ReleaseInfo] {
        allReleasesCalled = true
        if let delay { try? await Task.sleep(for: delay) }
        return try allReleasesResult.get()
    }
}

// MARK: - Tests

@MainActor
final class UpdateCheckerTests: XCTestCase {
    // MARK: - Version Parsing

    func testParseVersionValid() {
        XCTAssertEqual(UpdateChecker.parseVersion("1.2.3")?.0, 1)
        XCTAssertEqual(UpdateChecker.parseVersion("1.2.3")?.1, 2)
        XCTAssertEqual(UpdateChecker.parseVersion("1.2.3")?.2, 3)
    }

    func testParseVersionWithPrefix() {
        let v = UpdateChecker.parseVersion("v0.4.0")
        XCTAssertEqual(v?.0, 0)
        XCTAssertEqual(v?.1, 4)
        XCTAssertEqual(v?.2, 0)
    }

    func testParseVersionWithPreReleaseSuffix() {
        let v = UpdateChecker.parseVersion("v1.2.3-beta.1")
        XCTAssertEqual(v?.0, 1)
        XCTAssertEqual(v?.1, 2)
        XCTAssertEqual(v?.2, 3)
    }

    func testParseVersionInvalid() {
        XCTAssertNil(UpdateChecker.parseVersion("abc"))
        XCTAssertNil(UpdateChecker.parseVersion("1.2"))
        XCTAssertNil(UpdateChecker.parseVersion(""))
        XCTAssertNil(UpdateChecker.parseVersion("v"))
    }

    func testParseVersionDropsBuildMetadata() {
        // Semver build-metadata ("1.2.3+build42") is not handled: only the "-"
        // pre-release suffix is stripped, so "3+build42" fails Int parsing, the
        // part count drops below 3, and the whole string is rejected → the app
        // silently reports "no update". Pinned so a future "support build
        // metadata" change is a deliberate, tested choice rather than a surprise.
        XCTAssertNil(UpdateChecker.parseVersion("1.2.3+build42"))
        XCTAssertNil(UpdateChecker.parseVersion("v1.2.3+build42"))
    }

    // MARK: - Version Comparison

    func testIsNewerMajor() {
        XCTAssertTrue(UpdateChecker.isNewer((2, 0, 0), than: (1, 0, 0)))
        XCTAssertFalse(UpdateChecker.isNewer((1, 0, 0), than: (2, 0, 0)))
    }

    func testIsNewerMinor() {
        XCTAssertTrue(UpdateChecker.isNewer((1, 3, 0), than: (1, 2, 0)))
        XCTAssertFalse(UpdateChecker.isNewer((1, 2, 0), than: (1, 3, 0)))
    }

    func testIsNewerPatch() {
        XCTAssertTrue(UpdateChecker.isNewer((1, 2, 4), than: (1, 2, 3)))
        XCTAssertFalse(UpdateChecker.isNewer((1, 2, 3), than: (1, 2, 4)))
    }

    func testIsNewerSameVersion() {
        XCTAssertFalse(UpdateChecker.isNewer((1, 2, 3), than: (1, 2, 3)))
    }

    // MARK: - ReleaseInfo version

    func testReleaseInfoVersionParsed() {
        let info = makeRelease(tag: "v1.5.2")
        XCTAssertEqual(info.version?.0, 1)
        XCTAssertEqual(info.version?.1, 5)
        XCTAssertEqual(info.version?.2, 2)
    }

    // MARK: - checkNow: finds update

    func testCheckNowFindsUpdate() async {
        let provider = MockUpdateProvider()
        // Return a release newer than 0.0.0 (test bundle has no real version)
        provider.latestReleaseResult = .success(makeRelease(tag: "v99.0.0"))

        let checker = UpdateChecker(provider: provider)
        checker.checkNow()

        // Wait for the task to complete
        await yieldUntil { !checker.isChecking }

        XCTAssertEqual(provider.latestReleaseCallCount, 1)
        XCTAssertNotNil(checker.availableUpdate)
        XCTAssertEqual(checker.availableUpdate?.tagName, "v99.0.0")
        XCTAssertNotNil(checker.lastCheckDate)
        XCTAssertNil(checker.lastError)
    }

    // MARK: - checkNow: no update

    func testCheckNowNoUpdate() async {
        let provider = MockUpdateProvider()
        // Return a release that is older than current (0.0.0 effectively)
        provider.latestReleaseResult = .success(makeRelease(tag: "v0.0.0"))

        let checker = UpdateChecker(provider: provider)
        checker.checkNow()

        await yieldUntil { !checker.isChecking }

        XCTAssertNil(checker.availableUpdate)
        XCTAssertNotNil(checker.lastCheckDate)
    }

    // MARK: - checkNow: error

    func testCheckNowError() async {
        let provider = MockUpdateProvider()
        provider.latestReleaseResult = .failure(UpdateCheckerError.networkError("timeout"))

        let checker = UpdateChecker(provider: provider)
        checker.checkNow()

        await yieldUntil { !checker.isChecking }

        XCTAssertNil(checker.availableUpdate)
        XCTAssertNotNil(checker.lastError)
    }

    // MARK: - checkNow: sets isChecking

    func testCheckNowSetsIsChecking() async {
        let provider = MockUpdateProvider()
        provider.delay = .milliseconds(100)
        provider.latestReleaseResult = .success(makeRelease(tag: "v99.0.0"))

        let checker = UpdateChecker(provider: provider)
        checker.checkNow()

        XCTAssertTrue(checker.isChecking)

        await yieldUntil { !checker.isChecking }

        XCTAssertFalse(checker.isChecking)
    }

    // MARK: - Deduplication

    func testDeduplicationPreventsSecondCheck() async {
        let provider = MockUpdateProvider()
        provider.delay = .milliseconds(100)
        provider.latestReleaseResult = .success(makeRelease(tag: "v99.0.0"))

        let checker = UpdateChecker(provider: provider)
        checker.checkNow()
        checker.checkNow() // Should be ignored

        await yieldUntil { !checker.isChecking }

        XCTAssertEqual(provider.latestReleaseCallCount, 1, "the second checkNow must join the running check")
    }

    // MARK: - Pre-release mode

    func testPreReleaseModeUsesAllReleases() async {
        let provider = MockUpdateProvider()
        provider.allReleasesResult = .success([
            makeRelease(tag: "v99.1.0-beta", prerelease: true),
            makeRelease(tag: "v99.0.0"),
        ])

        let checker = UpdateChecker(provider: provider)
        checker.checkNow(includePreReleases: true)

        await yieldUntil { !checker.isChecking }

        XCTAssertTrue(provider.allReleasesCalled)
        XCTAssertEqual(provider.latestReleaseCallCount, 0)
        XCTAssertEqual(checker.availableUpdate?.tagName, "v99.1.0-beta")
    }

    func testStableModeUsesLatestRelease() async {
        let provider = MockUpdateProvider()
        provider.latestReleaseResult = .success(makeRelease(tag: "v99.0.0"))

        let checker = UpdateChecker(provider: provider)
        checker.checkNow(includePreReleases: false)

        await yieldUntil { !checker.isChecking }

        XCTAssertEqual(provider.latestReleaseCallCount, 1)
        XCTAssertFalse(provider.allReleasesCalled)
    }

    // MARK: - Error Descriptions

    func testUpdateCheckerErrorDescription() {
        let error: UpdateCheckerError = .networkError("connection refused")
        XCTAssertNotNil(error.errorDescription)
        XCTAssertEqual(error.errorDescription?.contains("connection refused"), true)
    }

    // MARK: - Periodic Checks

    /// Off, on and with pre-releases, each switched while the checks run, as in
    /// the app: they start once and live as long as it does.
    func testPeriodicChecksFollowTheSettings() async throws {
        let provider = MockUpdateProvider()
        provider.latestReleaseResult = .success(makeRelease(tag: "v99.0.0"))
        provider.allReleasesResult = .success([makeRelease(tag: "v99.1.0-beta", prerelease: true)])
        let clock = ManualClock()
        let checker = UpdateChecker(provider: provider, clock: clock)
        let settings = try makeIsolatedSettings()
        settings.checkForUpdates = false

        checker.startPeriodicChecks(settings: settings)
        let launchDelay = await clock.sleepingDeadlines()
        XCTAssertEqual(launchDelay, [.seconds(30)], "nothing is asked right at launch")
        await letTheChecksRun(clock, for: .seconds(30), checker)
        XCTAssertEqual(provider.latestReleaseCallCount, 0, "switched off")
        XCTAssertNil(checker.lastCheckDate)

        settings.checkForUpdates = true
        await letTheChecksRun(clock, for: .seconds(86400), checker)
        XCTAssertEqual(provider.latestReleaseCallCount, 1)
        XCTAssertFalse(provider.allReleasesCalled)
        XCTAssertEqual(checker.availableUpdate?.tagName, "v99.0.0")

        settings.includePreReleases = true
        await letTheChecksRun(clock, for: .seconds(86400), checker)
        XCTAssertTrue(provider.allReleasesCalled)
        XCTAssertEqual(provider.latestReleaseCallCount, 1)
        XCTAssertEqual(checker.availableUpdate?.tagName, "v99.1.0-beta")
    }

    /// Returns once the checks wait for their next turn, so past the decision
    /// whether to ask, and a question asked then has its answer.
    private func letTheChecksRun(_ clock: ManualClock, for duration: Duration, _ checker: UpdateChecker) async {
        await clock.advance(by: duration)
        let next = await clock.sleepingDeadlines()
        XCTAssertEqual(next, [clock.now.elapsed + .seconds(86400)], "the next check is a day later")
        await yieldUntil { !checker.isChecking }
    }

    func testCheckNowClearsLastError() async {
        let provider = MockUpdateProvider()
        provider.latestReleaseResult = .success(makeRelease(tag: "v99.0.0"))

        let checker = UpdateChecker(provider: provider)
        checker.lastError = "previous error"

        checker.checkNow()
        await yieldUntil { !checker.isChecking }

        XCTAssertNil(checker.lastError)
    }

    // MARK: - Helpers

    private func makeRelease(
        tag: String,
        prerelease: Bool = false,
    ) -> ReleaseInfo {
        ReleaseInfo(
            tagName: tag,
            name: "Release \(tag)",
            prerelease: prerelease,
            // swiftlint:disable:next force_unwrapping
            htmlURL: URL(string: "https://github.com/pasrom/meeting-transcriber/releases/tag/\(tag)")!,
            dmgURL: URL(string: "https://example.com/MeetingTranscriber.dmg"),
        )
    }

    private func yieldUntil(_ condition: () -> Bool, timeout: Double = 2.0) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
}
