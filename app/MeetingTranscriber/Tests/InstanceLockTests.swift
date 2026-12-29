@testable import Core
@testable import MeetingTranscriber
import XCTest

/// One copy of the app per data folder. The second copy is played by a second
/// `InstanceLock` on the same file: `flock` belongs to the open file, so two of
/// them in one process exclude each other as two processes do. What only two
/// real copies can show is that the launch asks at all
/// (`testTheLaunchLocksThenLooksForTracesThenMakesTheSettings` pins the lines).
@MainActor
final class InstanceLockTests: XCTestCase {
    private var url = URL(fileURLWithPath: "/dev/null")

    override func setUp() async throws {
        try await super.setUp()
        url = try makeTempDirectory(prefix: "instance_lock").appendingPathComponent("app.lock")
    }

    override func tearDown() async throws {
        InstanceLock.ofThisProcess = nil
        try await super.tearDown()
    }

    /// `claim` on a clock that only its own sleeps move. `during` runs before
    /// each sleep with the time waited so far.
    private func claim(
        _ lock: InstanceLock,
        isRunningApp: Bool = true,
        during: (Duration) -> Void = { _ in },
    ) -> (decision: InstanceLock.Decision, waited: Duration) {
        let start = ContinuousClock.now
        var clock = start
        let decision = lock.claim(
            isRunningApp: { _ in isRunningApp },
            now: { clock },
            sleep: { step in
                during(clock - start)
                clock += step
            },
        )
        return (decision, clock - start)
    }

    private func isHeld() -> Bool {
        if case .held = InstanceLock(at: url).attempt() { return true }
        return false
    }

    // MARK: - The lock

    func testTheFirstCopyStartsWithoutWaiting() {
        let (decision, waited) = claim(InstanceLock(at: url))
        XCTAssertEqual(decision, .start)
        XCTAssertEqual(waited, .zero)
    }

    func testTheFirstLaunchHasNoDataFolderYet() {
        let nested = url.deletingLastPathComponent().appendingPathComponent("not/yet/app.lock")
        XCTAssertEqual(InstanceLock(at: nested).attempt(), .taken)
    }

    func testTheHolderIsNamed() {
        let first = InstanceLock(at: url)
        XCTAssertEqual(first.attempt(), .taken)
        XCTAssertEqual(InstanceLock(at: url).attempt(), .held(.init(pid: getpid())))
        first.noteQuitting()
        XCTAssertEqual(InstanceLock(at: url).attempt(), .held(.init(pid: getpid(), isQuitting: true)))
    }

    /// A crash, a kill and a power loss leave the file behind, with the ID of a
    /// process that is gone or, reused, belongs to somebody else.
    func testAFileLeftBehindDoesNotHoldTheNextLaunchUp() throws {
        try Data("\(getpid())\n".utf8).write(to: url)
        let (decision, waited) = claim(InstanceLock(at: url))
        XCTAssertEqual(decision, .start)
        XCTAssertEqual(waited, .zero)
    }

    /// The same with a process that really dies: the kernel gives the lock back.
    func testAKilledHolderReleasesTheLock() async throws {
        let holder = Process()
        holder.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        holder.arguments = ["-e", "use Fcntl ':flock'; open(F, '+>>', $ARGV[0]) or die; flock(F, LOCK_EX) or die; sleep 60", url.path]
        try holder.run()
        defer { if holder.isRunning { holder.terminate() } }
        await waitFor(self.isHeld(), timeout: .seconds(10))
        XCTAssertTrue(isHeld(), "the other process never took the lock")

        kill(holder.processIdentifier, SIGKILL)
        holder.waitUntilExit()

        XCTAssertEqual(InstanceLock(at: url).attempt(), .taken)
    }

    /// A program the app started, a hook say, may outlive it.
    func testAProgramTheAppStartedDoesNotKeepTheLock() {
        var lock: InstanceLock? = InstanceLock(at: url)
        XCTAssertEqual(lock?.attempt(), .taken)
        var child: pid_t = 0
        var arguments: [UnsafeMutablePointer<CChar>?] = [strdup("/bin/sleep"), strdup("30"), nil]
        defer { arguments.forEach { free($0) } }
        XCTAssertEqual(posix_spawn(&child, "/bin/sleep", nil, nil, &arguments, environ), 0)
        defer {
            kill(child, SIGKILL)
            waitpid(child, nil, 0)
        }
        lock = nil // the app is gone
        XCTAssertEqual(InstanceLock(at: url).attempt(), .taken)
    }

    /// Without a lock to ask, the app starts as it always did.
    func testAnUnusableFileDoesNotKeepTheAppFromStarting() throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        let (decision, waited) = claim(InstanceLock(at: url))
        XCTAssertEqual(decision, .start)
        XCTAssertEqual(waited, .zero)
    }

    // MARK: - The second copy

    func testASecondCopyYieldsToARunningOne() {
        let first = InstanceLock(at: url)
        XCTAssertEqual(first.attempt(), .taken)
        let (decision, waited) = claim(InstanceLock(at: url))
        XCTAssertEqual(decision, .yield(to: getpid()))
        XCTAssertEqual(waited, .seconds(3))
    }

    /// The first copy was killed just now, or is told to quit a moment later.
    func testACopyThatEndsMeanwhileIsReplaced() {
        var first: InstanceLock? = InstanceLock(at: url)
        XCTAssertEqual(first?.attempt(), .taken)
        let (decision, waited) = claim(InstanceLock(at: url)) { if $0 >= .seconds(2) { first = nil } }
        XCTAssertEqual(decision, .start)
        XCTAssertLessThan(waited, .seconds(3))
    }

    /// An update or a restart after a permission change: the first copy finishes
    /// its recording, and yielding to it would leave no app at all.
    func testAQuittingCopyIsWaitedFor() {
        var first: InstanceLock? = InstanceLock(at: url)
        XCTAssertEqual(first?.attempt(), .taken)
        first?.noteQuitting()
        let (decision, waited) = claim(InstanceLock(at: url)) { if $0 >= .seconds(12) { first = nil } }
        XCTAssertEqual(decision, .start)
        XCTAssertGreaterThanOrEqual(waited, .seconds(12))
        XCTAssertLessThan(waited, .seconds(13))
    }

    func testAQuitThatNeverEndsDoesNotLeaveTheUserWithoutTheApp() async {
        var first: InstanceLock? = InstanceLock(at: url)
        XCTAssertEqual(first?.attempt(), .taken)
        first?.noteQuitting()
        let second = InstanceLock(at: url)
        let (decision, waited) = claim(second)
        XCTAssertEqual(decision, .start)
        XCTAssertEqual(waited, .seconds(20))

        // Once the stuck copy is gone the second one holds the folder, so a
        // third finds it.
        first = nil
        await waitFor(self.isHeld(), timeout: .seconds(5))
        XCTAssertTrue(isHeld())
        withExtendedLifetime(second) {}
    }

    /// Whom macOS does not list as a running app of this bundle, nobody can be
    /// pointed at. The answer is injected: whether a process that cannot die is
    /// still listed has not been measured. If it is, the user gets the notice.
    func testAHolderThatIsNoRunningAppIsNotYieldedTo() {
        let first = InstanceLock(at: url)
        XCTAssertEqual(first.attempt(), .taken)
        XCTAssertEqual(claim(InstanceLock(at: url), isRunningApp: false).decision, .start)
    }

    // MARK: - Wiring

    /// The holder may hang, and the user would otherwise see nothing happen.
    func testTheUserIsPointedAtTheRunningCopy() {
        let first = InstanceLock(at: url)
        XCTAssertEqual(first.attempt(), .taken)
        var pointedAt: [pid_t] = []
        let starts = InstanceLock.claimForThisProcess(
            at: url, limits: .init(grace: .zero), isRunningApp: { _ in true }, pointTo: { pointedAt.append($0) },
        )
        XCTAssertFalse(starts)
        XCTAssertEqual(pointedAt, [getpid()])
        XCTAssertNil(InstanceLock.ofThisProcess)
    }

    func testACopyThatStartsPointsNobodyAnywhere() {
        var pointedAt: [pid_t] = []
        let starts = InstanceLock.claimForThisProcess(
            at: url, limits: .init(), isRunningApp: { _ in true }, pointTo: { pointedAt.append($0) },
        )
        XCTAssertTrue(starts)
        XCTAssertEqual(pointedAt, [])
        XCTAssertNotNil(InstanceLock.ofThisProcess)
    }

    /// No test calls the real notice, which would put a dialog on the screen.
    func testTheNoticeIsShownForEveryCopyThatGivesWay() throws {
        let source = try appSourceText("Core/InstanceLock.swift")
        XCTAssertTrue(source.contains("isRunningApp: LivenessMarker.isRunningInstance, pointTo: pointUser)"))
        XCTAssertTrue(source.contains("CFUserNotificationDisplayNotice("))
        XCTAssertTrue(InstanceLock.alreadyRunningText.contains("does not respond"))
    }

    /// A copy that does not hold the lock must not put its own words into the file.
    func testACopyWithoutTheLockDoesNotAnnounceItsQuit() {
        let first = InstanceLock(at: url)
        XCTAssertEqual(first.attempt(), .taken)
        let second = InstanceLock(at: url)
        _ = second.attempt()
        second.noteQuitting()
        XCTAssertEqual(InstanceLock(at: url).attempt(), .held(.init(pid: getpid())))
    }

    func testAQuitRequestIsAnnounced() {
        let lock = InstanceLock(at: url)
        XCTAssertEqual(lock.attempt(), .taken)
        InstanceLock.ofThisProcess = lock
        _ = AppDelegate().shouldTerminate(replyingTo: QuitTestSender())
        XCTAssertEqual(InstanceLock(at: url).attempt(), .held(.init(pid: getpid(), isQuitting: true)))
    }

    /// The dev and the release build share the data folder and may run together.
    func testEachBundleHasItsOwnLockInTheDataFolder() {
        XCTAssertEqual(
            AppPaths.instanceLock,
            AppPaths.dataDir.appendingPathComponent("\(Bundle.main.bundleIdentifier ?? "MeetingTranscriber").lock"),
        )
    }

    /// No test enters `AppLauncher.main()`, so its order is pinned on the source.
    func testTheLaunchLocksThenLooksForTracesThenMakesTheSettings() throws {
        let source = try appSourceText("App/AppLauncher.swift")
        func position(_ text: String) throws -> String.Index {
            try XCTUnwrap(source.range(of: text), "\(text) is gone").lowerBound
        }
        let claim = try position("guard InstanceLock.claimForThisProcess() else { exit(0) }")
        XCTAssertLessThan(try position("LocalVQESelftest.run("), claim, "the selftest may run beside the app")
        let traces = try position("let traces = InstallTraces.ofThisApp()")
        XCTAssertLessThan(claim, traces, "a copy that was still ending may have stored settings")
        let takeOver = try position("previousExit = FirstLaunch.takeOver(traces: traces)")
        XCTAssertLessThan(traces, takeOver)
        XCTAssertLessThan(takeOver, try position("MeetingTranscriberApp.main()"), "making the settings stores keys")
    }
}
