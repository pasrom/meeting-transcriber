@testable import Audio
@testable import Core
@testable import Detection
@testable import MeetingTranscriber
@testable import Pipeline
import XCTest

/// When the disk space warning comes, how often, and that a disk that does not
/// answer holds nothing up.
@MainActor
final class RecordingSpaceMonitorTests: XCTestCase {
    /// What the disks report. Read from the monitor's own threads.
    private final class Disks: @unchecked Sendable {
        private let lock = NSLock()
        private var free: [RecordingSpaceMonitor.Disk: VolumeSpace] = [:]
        private var counts: [RecordingSpaceMonitor.Disk: Int] = [:]
        private var hanging: DispatchSemaphore?
        private(set) var readOnMainThread = false

        /// Room for that many minutes of a new two-track recording, `plain` of
        /// them without purging anything.
        func set(_ disk: RecordingSpaceMonitor.Disk, minutes: Int64, plain: Int64? = nil) {
            let bytesPerMinute: Int64 = 60 * 192_000
            let space = VolumeSpace(
                availableBytes: minutes * bytesPerMinute, plainBytes: (plain ?? minutes) * bytesPerMinute,
                volumeName: disk == .mac ? "Mac" : "NAS",
            )
            lock.withLock { free[disk] = space }
        }

        func reads(_ disk: RecordingSpaceMonitor.Disk) -> Int {
            lock.withLock { counts[disk, default: 0] }
        }

        func hangOutputFolder() -> DispatchSemaphore {
            let semaphore = DispatchSemaphore(value: 0)
            lock.withLock { hanging = semaphore }
            return semaphore
        }

        func read(_ disk: RecordingSpaceMonitor.Disk) -> VolumeSpace? {
            let (space, wait) = lock.withLock {
                counts[disk, default: 0] += 1
                if Thread.isMainThread { readOnMainThread = true }
                return (free[disk], disk == .outputFolder ? hanging : nil)
            }
            wait?.wait()
            return space
        }
    }

    /// Lets the monitor's interval pass when the test says so.
    @MainActor
    private final class Ticker {
        private(set) var allowed = 0
        private var isClosed = false
        /// How often someone has waited here.
        private(set) var sleeps = 0
        private(set) var elapsed: TimeInterval = 0

        func tick(after seconds: TimeInterval = RecordingSpaceMonitor.interval) {
            elapsed += seconds
            allowed += 1
        }

        /// Ends every monitor that waits here.
        func close() {
            isClosed = true
        }

        func sleep() async throws {
            sleeps += 1
            while allowed == 0 {
                if isClosed { throw CancellationError() }
                try await Task.sleep(for: .milliseconds(1))
            }
            allowed -= 1
        }
    }

    private let disks = Disks()
    private let ticker = Ticker()
    private let notifier = RecordingNotifier()

    private func makeMonitor() -> RecordingSpaceMonitor {
        addTeardownBlock { [ticker] in await ticker.close() }
        return RecordingSpaceMonitor(
            notifier: notifier,
            outputFolder: { .init(bookmark: nil, standIn: URL(fileURLWithPath: "/nowhere")) },
            recordOnly: { false },
            read: { [disks] disk, _ in disks.read(disk) },
            now: { [ticker] in Date(timeIntervalSince1970: 1_000_000 + ticker.elapsed) },
            sleep: { [ticker] _ in try await ticker.sleep() },
        )
    }

    private var isCapturing = true
    /// Readings the monitor has judged, both disks together, whatever came of
    /// it. It asks whether the recorder runs once in each judgement, and at a
    /// start until it does.
    private var judged = 0

    private func start(_ monitor: RecordingSpaceMonitor) {
        judged -= 1 // the question of the start itself
        monitor.start(channels: .micAndApp) { [weak self] in
            self?.judged += 1
            return self?.isCapturing ?? false
        }
    }

    /// The judgement runs in one step on the main actor, so what it decided is
    /// done when the count is reached.
    private func waitForJudgements(_ count: Int, line: UInt = #line) async {
        await waitFor { self.judged >= count }
        XCTAssertEqual(judged, count, line: line)
    }

    /// Lets one interval pass and waits for both disks to be judged again.
    private func checkAgain(line: UInt = #line) async {
        let before = judged
        ticker.tick()
        await waitForJudgements(before + 2, line: line)
    }

    func testAShortDiskIsToldAtTheStart() async throws {
        disks.set(.mac, minutes: 35)
        let monitor = makeMonitor()
        start(monitor)
        await waitForJudgements(2)

        let call = try XCTUnwrap(notifier.calls.first)
        XCTAssertEqual(call.title, RecordingSpaceMonitor.title)
        XCTAssertTrue(call.body.hasPrefix("Free up space on \u{201C}Mac\u{201D}."), call.body)
        XCTAssertTrue(call.body.contains("about 35 more minutes"), call.body)
        XCTAssertEqual(call.urgency, .timeSensitive)
        XCTAssertNotNil(monitor.menuLine)
        XCTAssertFalse(disks.readOnMainThread)
    }

    func testEnoughRoomSaysNothing() async {
        disks.set(.mac, minutes: 61)
        let monitor = makeMonitor()
        start(monitor)
        await waitForJudgements(2)
        XCTAssertTrue(notifier.calls.isEmpty)
        XCTAssertNil(monitor.menuLine)
    }

    func testADiskThatFillsUpIsToldEarlyAndOnceMoreInTheEnd() async {
        disks.set(.mac, minutes: 500)
        let monitor = makeMonitor()
        start(monitor)
        await waitForJudgements(2)
        XCTAssertTrue(notifier.calls.isEmpty)

        disks.set(.mac, minutes: 50)
        await checkAgain()
        XCTAssertEqual(notifier.calls.count, 1)

        // Space comes and goes: the menu follows, the notification does not.
        disks.set(.mac, minutes: 500)
        await checkAgain()
        XCTAssertNil(monitor.menuLine)
        disks.set(.mac, minutes: 20)
        await checkAgain()
        XCTAssertNotNil(monitor.menuLine)
        XCTAssertEqual(notifier.calls.count, 1)

        disks.set(.mac, minutes: 9)
        await checkAgain()
        XCTAssertEqual(notifier.calls.count, 2, "the last one")
        disks.set(.mac, minutes: 1)
        await checkAgain()
        XCTAssertEqual(notifier.calls.count, 2)

        monitor.stop()
        XCTAssertNil(monitor.menuLine)
        let before = judged
        start(monitor)
        await waitForJudgements(before + 2)
        XCTAssertEqual(notifier.calls.count, 3, "the next recording is told again")
        await checkAgain()
        XCTAssertEqual(notifier.calls.count, 3, "its first was the last one already")
    }

    /// macOS may promise far more than is free. Near the end only what is free
    /// counts.
    func testSpaceThatWouldHaveToBePurgedDoesNotHideAFullDisk() async {
        disks.set(.mac, minutes: 500, plain: 15)
        let monitor = makeMonitor()
        start(monitor)
        await waitForJudgements(2)
        XCTAssertTrue(notifier.calls.isEmpty)

        disks.set(.mac, minutes: 500, plain: 9)
        await checkAgain()
        XCTAssertEqual(notifier.calls.count, 1)
        XCTAssertEqual(notifier.calls.first?.body.contains("about 8 more minutes"), true, notifier.calls.first?.body ?? "")
        XCTAssertNotNil(monitor.menuLine)
    }

    /// While the mix of a stopped recording is written.
    func testARecordingThatWasStoppedIsNotWarnedAbout() async {
        disks.set(.mac, minutes: 500)
        let monitor = makeMonitor()
        start(monitor)
        await waitForJudgements(2)

        isCapturing = false
        disks.set(.mac, minutes: 5)
        await checkAgain()
        XCTAssertTrue(notifier.calls.isEmpty)
        XCTAssertNil(monitor.menuLine)
    }

    func testAFullOutputFolderDoesNotHideAFullMac() async {
        disks.set(.mac, minutes: 500)
        disks.set(.outputFolder, minutes: 10)
        let monitor = makeMonitor()
        start(monitor)
        await waitForJudgements(2)
        XCTAssertEqual(notifier.calls.count, 1)
        XCTAssertEqual(notifier.calls.first?.body.contains("NAS"), true)

        disks.set(.outputFolder, minutes: 5)
        await checkAgain()
        XCTAssertEqual(notifier.calls.count, 1, "the folder is told of once")

        disks.set(.mac, minutes: 40)
        await checkAgain()
        XCTAssertEqual(notifier.calls.count, 2)
        XCTAssertEqual(notifier.calls.last?.body.contains("Mac"), true)
        XCTAssertEqual(monitor.menuLine?.contains("Mac"), true)

        disks.set(.mac, minutes: 5)
        await checkAgain()
        XCTAssertEqual(notifier.calls.count, 3, "the last one, right before audio is lost")
        XCTAssertEqual(notifier.calls.last?.body.contains("Mac"), true)
        disks.set(.mac, minutes: 1)
        await checkAgain()
        XCTAssertEqual(notifier.calls.count, 3, "never more than three")
    }

    func testAFullMacDoesNotHideAFullOutputFolder() async {
        disks.set(.mac, minutes: 5)
        let monitor = makeMonitor()
        start(monitor)
        await waitForJudgements(2)
        XCTAssertEqual(notifier.calls.count, 1)

        disks.set(.outputFolder, minutes: 40)
        await checkAgain()
        XCTAssertEqual(notifier.calls.count, 2)
        XCTAssertEqual(notifier.calls.last?.body.contains("NAS"), true)
    }

    /// A recorder that takes its time to be built must not cost the check at
    /// the start, whose next one comes a minute later.
    func testTheFirstCheckWaitsForTheRecorder() async {
        disks.set(.mac, minutes: 35)
        isCapturing = false
        let monitor = makeMonitor()
        start(monitor)
        await waitFor { self.ticker.sleeps == 1 }
        XCTAssertEqual(ticker.sleeps, 1)
        XCTAssertEqual(disks.reads(.mac), 0)

        isCapturing = true
        ticker.tick(after: RecordingSpaceMonitor.recorderPoll)
        await waitFor { !self.notifier.calls.isEmpty }
        XCTAssertEqual(notifier.calls.count, 1)
    }

    /// Whether it waits for the recorder or for the next check.
    func testTheTimerEndsWithItsMonitor() async {
        for capturing in [false, true] {
            isCapturing = capturing
            let before = ticker.sleeps
            weak var released: RecordingSpaceMonitor?
            do {
                let monitor = makeMonitor()
                released = monitor
                start(monitor)
                await waitFor { self.ticker.sleeps == before + 1 }
            }
            await waitFor { released == nil }
            XCTAssertNil(released)

            ticker.tick()
            await waitFor { self.ticker.allowed == 0 }
            await allowTime(.milliseconds(100)) { self.ticker.sleeps > before + 1 }
            XCTAssertEqual(ticker.sleeps, before + 1, "capturing: \(capturing)")
        }
    }

    /// A network folder that never answers: the Mac's own disk is still read at
    /// every interval, and nobody asks the dead folder a second time, in this
    /// recording or the next.
    func testADiskThatHangsHoldsUpNothing() async {
        let hang = disks.hangOutputFolder()
        disks.set(.mac, minutes: 500)
        disks.set(.outputFolder, minutes: 10)
        let monitor = makeMonitor()
        start(monitor)
        await waitForJudgements(1)
        // It hangs only once its thread runs, which nothing below waits for.
        await waitFor { self.disks.reads(.outputFolder) == 1 }

        disks.set(.mac, minutes: 10)
        ticker.tick()
        await waitForJudgements(2)
        XCTAssertEqual(notifier.calls.count, 1, "told of the Mac's disk")

        disks.set(.mac, minutes: 500)
        start(monitor)
        await waitForJudgements(3)
        XCTAssertEqual(disks.reads(.outputFolder), 1)
        XCTAssertEqual(notifier.calls.count, 1)

        // Its answer was for the recording before, so it is asked again.
        hang.signal()
        hang.signal()
        await waitForJudgements(4)
        XCTAssertEqual(disks.reads(.outputFolder), 2)
        XCTAssertEqual(notifier.calls.count, 2)
    }

    // MARK: - Reading a disk

    func testAnOutputFolderOnTheSameVolumeIsNotReadOnItsOwn() throws {
        let staging = try makeTempDirectory(prefix: "RecordingSpace")
        let folder = RecordingSpaceMonitor.OutputFolder(
            bookmark: nil, standIn: staging.appendingPathComponent("not/there/yet", isDirectory: true),
        )
        XCTAssertNil(RecordingSpaceMonitor.readDisk(.outputFolder, outputFolder: folder, stagingFolder: staging))
        let mac = try XCTUnwrap(RecordingSpaceMonitor.readDisk(.mac, outputFolder: folder, stagingFolder: staging))
        XCTAssertGreaterThan(mac.availableBytes, 0)
        XCTAssertNotNil(mac.volumeName)
    }

    /// Preboot is a volume of its own on every Mac, and one that reports 0 for
    /// important usage, as network volumes do, so the plain figure counts.
    func testAnOutputFolderOnAnotherVolumeIsReadUnlessTheBookmarkNamesAnotherFolder() throws {
        let staging = try makeTempDirectory(prefix: "RecordingSpace")
        let preboot = URL(fileURLWithPath: "/System/Volumes/Preboot")
        let folder = RecordingSpaceMonitor.OutputFolder(bookmark: nil, standIn: preboot)
        let space = RecordingSpaceMonitor.readDisk(.outputFolder, outputFolder: folder, stagingFolder: staging)
        XCTAssertGreaterThan(try XCTUnwrap(space).availableBytes, 0)

        // The bookmark wins over the stand-in.
        let chosen = try staging.bookmarkData(options: .withSecurityScope)
        XCTAssertNil(RecordingSpaceMonitor.readDisk(
            .outputFolder, outputFolder: .init(bookmark: chosen, standIn: preboot), stagingFolder: staging,
        ))
    }

    // MARK: - Wiring

    private func makeController(
        _ monitor: RecordingSpaceMonitor, recorder: (any RecordingProvider)? = nil,
        detector: any MeetingDetecting = makeSilentDetector(), onRecorder: @escaping @MainActor () -> Void = {},
    ) throws -> WatchingController {
        try makeWatchingController(
            logDir: makeTempDirectory(prefix: "RecordingSpace"), notifier: notifier,
            makeDetector: { detector },
            makeRecorder: {
                onRecorder()
                return recorder ?? makeMockRecorder()
            },
            recordingSpace: monitor,
        )
    }

    private func diskWarnings() -> Int {
        notifier.calls.count { $0.title == RecordingSpaceMonitor.title }
    }

    func testARecordingIsWatchedFromItsStartToItsStop() async throws {
        disks.set(.mac, minutes: 10)
        let monitor = makeMonitor()
        let controller = try makeController(monitor)
        controller.startMicrophoneRecording()
        await waitFor { self.diskWarnings() == 1 }
        XCTAssertEqual(diskWarnings(), 1)
        XCTAssertNotNil(monitor.menuLine)

        await controller.stopManualRecording()
        XCTAssertNil(monitor.menuLine)
    }

    /// One app whose calls follow each other without a gap.
    private final class BackToBackCalls: MeetingDetecting {
        var call = "first"

        func checkOnce() -> DetectedMeeting? {
            DetectedMeeting(pattern: .zoom, windowTitle: "Zoom Meeting", ownerName: "zoom.us", windowPID: 9999)
        }

        func isMeetingActive(_: DetectedMeeting) -> Bool {
            true
        }

        func activeCalls(_: DetectedMeeting) -> ActiveCalls {
            .ids([call])
        }

        func reset(appName _: String?) {}
    }

    /// Nothing of the last call's warning is left when the next one is recorded.
    func testTheNextCallAfterASplitIsWarnedAboutOnItsOwn() async throws {
        disks.set(.mac, minutes: 40)
        let monitor = makeMonitor()
        let calls = BackToBackCalls()
        var linesAtTheStart: [String?] = []
        let controller = try makeController(monitor, detector: calls) { linesAtTheStart.append(monitor.menuLine) }
        controller.settings.pollInterval = 1
        controller.toggleWatching(userInitiated: false)
        await waitFor { linesAtTheStart.count == 1 }
        ticker.tick(after: RecordingSpaceMonitor.recorderPoll)
        await waitFor { self.diskWarnings() == 1 }
        XCTAssertEqual(diskWarnings(), 1)
        XCTAssertNotNil(monitor.menuLine)

        calls.call = "second"
        await waitFor { linesAtTheStart.count == 2 }
        XCTAssertEqual(linesAtTheStart, [nil, nil])
        ticker.tick(after: RecordingSpaceMonitor.recorderPoll)
        await waitFor { self.diskWarnings() == 2 }
        XCTAssertEqual(diskWarnings(), 2)
        XCTAssertNotNil(monitor.menuLine)
        await controller.finishForQuit()
    }

    /// The controller tells the monitor when the recorder has stopped, which is
    /// before the recording leaves its state.
    func testTheMonitorLearnsThatTheRecorderStopped() async throws {
        disks.set(.mac, minutes: 500)
        let monitor = makeMonitor()
        let recorder = SlowMixRecorder()
        let controller = try makeController(monitor, recorder: recorder)
        controller.startMicrophoneRecording()
        await waitFor { self.disks.reads(.mac) == 1 }

        let stop = Task { await controller.stopManualRecording() }
        await waitFor { recorder.mixesStarted == 1 }
        disks.set(.mac, minutes: 10)
        // A disk is read again only once its last reading is judged, so the
        // third one proves that the second, the first of a full disk, was. An
        // interval that ends before the judgement reads nothing, hence the
        // repeated ticks.
        await waitFor {
            if self.ticker.allowed == 0, self.disks.reads(.mac) < 3 { self.ticker.tick() }
            return self.disks.reads(.mac) >= 3
        }
        XCTAssertGreaterThanOrEqual(disks.reads(.mac), 3)
        XCTAssertEqual(recorder.mixesFinished, 0)
        XCTAssertEqual(diskWarnings(), 0)
        recorder.gate.release()
        await stop.value
    }

    func testTheMenuLineOfTheAppComesFromItsMonitor() async throws {
        disks.set(.mac, minutes: 10)
        var environment = try makeIsolatedPipelineEnvironment()
        environment.readDiskSpace = { [disks] disk, _ in disks.read(disk) }
        let state = try AppState(pipelineEnvironment: environment, settings: makeIsolatedSettings(), notifier: notifier)
        XCTAssertNil(state.lowDiskSpaceLine)
        start(state.watching.recordingSpace)
        await waitForJudgements(2)
        XCTAssertNotNil(state.lowDiskSpaceLine)
        XCTAssertEqual(diskWarnings(), 1)
        state.watching.recordingSpace.stop()
    }
}
