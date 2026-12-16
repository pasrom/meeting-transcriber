@testable import AudioTapLib
import CoreAudio
import XCTest

/// The reading of the helpers `ChromiumHelperFilter` left out of the tap
/// (issue #1096): which probes ask, that the answer stays out of
/// `ProbeSnapshot.processes`, and the one line it becomes.
final class DroppedHelperProbeTests: XCTestCase {
    private let processes = [TappedProcess(pid: 1, audioObjectID: 11)]

    /// Left-out helpers 300, the video-capture service, and 400, a renderer,
    /// named `Helper<pid>` as the selection read them.
    private static let leftOut = [
        DroppedHelper(pid: 300, name: "Helper300", role: "utility/video_capture.mojom.VideoCaptureService"),
        DroppedHelper(pid: 400, name: "Helper400", role: "renderer"),
    ]

    private var rendering: [DroppedHelperState] {
        [
            DroppedHelperState(helper: Self.leftOut[0], isRunningOutput: .value(false)),
            DroppedHelperState(helper: Self.leftOut[1], isRunningOutput: .value(true)),
        ]
    }

    private func state(_ pid: pid_t, _ reading: ProcessOutputState.Reading<Bool>?) -> DroppedHelperState {
        DroppedHelperState(helper: DroppedHelper(pid: pid, name: "Helper\(pid)", role: "renderer"), isRunningOutput: reading)
    }

    /// Diagnostics whose tapped process reads not running and whose left-out
    /// helpers read `rendering`, reporting each reading to `heard`.
    private func diagnostics(
        _ heard: Heard,
        leavingOut droppedHelpers: [DroppedHelper] = DroppedHelperProbeTests.leftOut,
        delayedWork: SilentTrackDiagnostics.DelayedWork? = nil,
    ) -> SilentTrackDiagnostics {
        let rendering = rendering
        let notRunning = SilentTrackDiagnostics.ProbeSnapshot(
            processes: processes.map { process in
                ProcessOutputState(process: process, isRunningOutput: .value(false), outputDevices: .value([]))
            },
            device: nil,
        )
        let readDropped: SilentTrackDiagnostics.DroppedHelperProbe = { helpers in
            rendering.filter { state in helpers.contains(state.helper) }
        }
        return SilentTrackDiagnostics(
            probe: { _, _ in notRunning },
            sink: heard.sink,
            delayedWork: delayedWork,
            droppedHelpers: droppedHelpers,
            droppedHelperProbe: readDropped,
        )
    }

    @available(macOS 14.2, *)
    private func capture(_ diagnostics: SilentTrackDiagnostics) -> AppAudioCapture {
        AppAudioCapture(
            pids: [1],
            outputFileDescriptor: FileHandle.nullDevice.fileDescriptor,
            attemptBody: nil,
            silentTrackDiagnostics: diagnostics,
        )
    }

    // MARK: - Which probes ask

    func testAProbeThatAsksGetsTheLeftOutHelpersBesideTheTappedProcesses() throws {
        let heard = Heard(expectation(description: "read"))
        diagnostics(heard).probeAsync(processes, aggregateID: 0, reason: "zero run started", readDroppedHelpers: true)
        let snapshot = try heard.snapshot(self)
        XCTAssertEqual(snapshot.droppedHelpers, rendering)
        XCTAssertEqual(snapshot.processes.map(\.process), processes, "the helpers never join the tapped processes")
    }

    func testAProbeThatDoesNotAskReadsNoHelper() throws {
        let heard = Heard(expectation(description: "read"))
        diagnostics(heard).probeAsync(processes, aggregateID: 0, reason: "start")
        XCTAssertEqual(try heard.snapshot(self).droppedHelpers, [])
    }

    func testATapThatLeftNothingOutAddsNoReading() throws {
        let heard = Heard(expectation(description: "read"))
        diagnostics(heard, leavingOut: [])
            .probeAsync(processes, aggregateID: 0, reason: "zero run started", readDroppedHelpers: true)
        XCTAssertEqual(try heard.snapshot(self).droppedHelpers, [], "no line for an app the filter left alone")
    }

    func testTheNoFirstBufferProbesAsk() throws {
        let heard = Heard(expectation(description: "read"))
        let clock = ProbeClock()
        // Held: an armed probe holds its diagnostics weakly.
        let diagnostics = diagnostics(heard) { clock.arm($0, $1) }
        diagnostics.scheduleNoBufferProbes(processes, aggregateID: 8, schedule: .init(offsets: [5]))
        clock.fireAll()
        let snapshot = try heard.snapshot(self)
        XCTAssertEqual(heard.reason, "no buffers after 5 s")
        XCTAssertEqual(snapshot.droppedHelpers, rendering)
    }

    func testTheZeroRunProbeAsks() throws {
        guard #available(macOS 14.2, *) else { throw XCTSkip("process taps need macOS 14.2") }
        let heard = Heard(expectation(description: "read"))
        let capture = capture(diagnostics(heard))
        capture.observeSilentTrack(ages: ages(energy: 0.5), processes: processes)
        capture.observeSilentTrack(ages: ages(energy: 11.0), processes: processes)
        let snapshot = try heard.snapshot(self)
        XCTAssertEqual(heard.reason, "zero run started")
        XCTAssertEqual(snapshot.droppedHelpers, rendering)
    }

    func testTheSilentSinceTheFirstBufferProbeAsks() throws {
        guard #available(macOS 14.2, *) else { throw XCTSkip("process taps need macOS 14.2") }
        let heard = Heard(expectation(description: "read"))
        let capture = capture(diagnostics(heard))
        for _ in 0 ..< 2 * SilentTrackObserver.silentSinceFirstBufferTicks {
            capture.observeSilentTrack(ages: ages(energy: nil), processes: processes)
        }
        let snapshot = try heard.snapshot(self)
        XCTAssertEqual(heard.reason, "silent since the first buffer")
        XCTAssertEqual(snapshot.droppedHelpers, rendering)
    }

    /// At stop nothing is expected to render, so the reading would say nothing
    /// (`NoFirstBufferProbeSchedule`).
    func testTheStopProbeDoesNotAsk() throws {
        guard #available(macOS 14.2, *) else { throw XCTSkip("process taps need macOS 14.2") }
        let heard = Heard(expectation(description: "read"))
        let capture = capture(diagnostics(heard))
        capture.logSilentTrackSummary()
        let snapshot = try heard.snapshot(self)
        XCTAssertEqual(heard.reason, "stop")
        XCTAssertEqual(snapshot.droppedHelpers, [])
    }

    // MARK: - Configuration to capture

    /// The names a later probe checks a pid against, and the roles its line
    /// names, are the ones the selection read: the session hands each
    /// left-out helper to the capture's diagnostics as it is.
    func testTheSessionHandsEachLeftOutHelperToTheCapturesDiagnostics() throws {
        guard #available(macOS 14.2, *) else { throw XCTSkip("process taps need macOS 14.2") }
        let capture = AudioCaptureSession.makeAppCapture(
            AudioCaptureConfiguration(
                pids: [1], appOutputURL: nil, micOutputURL: nil, sampleRate: 48000, channels: 2,
                droppedHelpers: Self.leftOut,
            ),
            fileDescriptor: FileHandle.nullDevice.fileDescriptor,
            attemptBody: nil,
            eventLog: CaptureEventLog(),
        )
        XCTAssertEqual(capture.silentTrackDiagnostics.droppedHelpers, Self.leftOut)
    }

    func testAConfigurationLeavesNothingOutByDefault() {
        let configuration = AudioCaptureConfiguration(
            pids: [1], appOutputURL: nil, micOutputURL: nil, sampleRate: 48000, channels: 2,
        )
        XCTAssertEqual(configuration.droppedHelpers, [])
    }

    // MARK: - The line

    func testTheLineNamesOnlyTheHelpersThatRender() {
        let states = rendering + [state(500, nil), state(600, .failed(-1))]
        XCTAssertEqual(
            DroppedHelperState.line(for: "zero run started", states),
            "(zero run started): isRunningOutput=true for Helper400(400) renderer; "
                + "4 left out, 1 without a process object, 1 unreadable",
        )
    }

    /// The whole line is one argument to the unified log, which cuts after
    /// 1015 UTF-8 bytes. With many helpers rendering at once, and CJK names at
    /// three bytes a character, the list is cut short with a count of the
    /// rest, and the counts at the end always survive.
    func testManyRenderingHelpersAreCappedWithinTheByteBudget() {
        let name = "\u{4F01}\u{4E1A}\u{5FAE}\u{4FE1} Helper (Renderer)"
        let states = (1000 ..< 1040).map { pid in
            DroppedHelperState(helper: DroppedHelper(pid: pid, name: name, role: "renderer"), isRunningOutput: .value(true))
        }
        let line = DroppedHelperState.line(for: "no buffers after 30 s", states)

        XCTAssertLessThanOrEqual(line.utf8.count, maxLogLineBytes, line)
        // The log's own limit, not the constant under test: a budget raised
        // past it would still pass the line above.
        XCTAssertLessThanOrEqual(line.utf8.count, 1015, "the unified log would cut this line")
        XCTAssertTrue(line.hasSuffix("; 40 left out"), line)
        let named = line.components(separatedBy: name).count - 1
        let more = line.components(separatedBy: ", +").last.flatMap { Int($0.prefix(while: \.isNumber)) }
        XCTAssertGreaterThan(named, 0)
        XCTAssertEqual(named + (more ?? 0), 40, line)
    }

    func testTheLineSaysNoneWhenNoHelperRenders() {
        let states = [state(300, .value(false)), state(500, nil)]
        XCTAssertEqual(
            DroppedHelperState.line(for: "stop", states),
            "(stop): isRunningOutput=true for none; 2 left out, 1 without a process object",
        )
    }

    // MARK: - The reading

    /// A live process that never used Core Audio, under the name it really
    /// has, so the pid-reuse check passes and only the translation to a
    /// process object can fail. Terminated at teardown.
    private func helperWithoutAProcessObject() throws -> DroppedHelper {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["30"]
        try child.run()
        addTeardownBlock {
            child.terminate()
            child.waitUntilExit()
        }
        let helper = DroppedHelper(pid: child.processIdentifier, name: "sleep", role: "gpu-process")
        XCTAssertEqual(getExecutableName(pid: helper.pid), helper.name, "precondition: the name check passes")
        return helper
    }

    /// The live reads against a running process with no process object:
    /// nothing to ask, rather than a made-up reading.
    func testAHelperWithoutAProcessObjectReadsAsSuch() throws {
        let helper = try helperWithoutAProcessObject()
        XCTAssertEqual(
            DroppedHelperState.readAll([helper]),
            [DroppedHelperState(helper: helper, isRunningOutput: nil)],
        )
    }

    /// The diagnostics' default helper read is the live one: a probe that
    /// asks reads each left-out helper through it, with nothing injected.
    func testTheDefaultHelperReadIsTheLiveOne() throws {
        let helper = try helperWithoutAProcessObject()
        let heard = Heard(expectation(description: "read"))
        let diagnostics = SilentTrackDiagnostics(
            probe: { _, _ in .init(processes: [], device: nil) },
            sink: heard.sink,
            droppedHelpers: [helper],
        )
        diagnostics.probeAsync(processes, aggregateID: 0, reason: "zero run started", readDroppedHelpers: true)
        XCTAssertEqual(
            try heard.snapshot(self).droppedHelpers,
            [DroppedHelperState(helper: helper, isRunningOutput: nil)],
        )
    }

    /// Each helper keeps the name and role the selection read; the probe
    /// reads only whether it renders.
    func testEachHelperIsReadWithTheRoleTheSelectionRead() {
        let states = DroppedHelperState.readAll(
            Self.leftOut,
            name: { "Helper\($0)" },
            objectID: { AudioObjectID($0) },
            isRunningOutput: { .value($0 == 400) },
        )
        XCTAssertEqual(states, rendering)
    }

    /// A pid that now carries another name was given to an unrelated process
    /// after the helper exited, and the line must not name that process.
    func testAPidNowCarryingAnotherNameIsNotNamed() {
        let states = DroppedHelperState.readAll(
            [Self.leftOut[1]],
            name: { _ in "Something Else" },
            objectID: { AudioObjectID($0) },
            isRunningOutput: { _ in .value(true) },
        )
        XCTAssertEqual(states, [DroppedHelperState(helper: Self.leftOut[1], isRunningOutput: nil)])
    }

    /// `?` is the name lookup's failure value, so a helper whose name reads
    /// `?` now is not named, even when it also read `?` at selection.
    func testAHelperWhoseNameCannotBeReadIsNotNamed() {
        let helper = DroppedHelper(pid: 400, name: "?", role: "renderer")
        let states = DroppedHelperState.readAll(
            [helper],
            name: { _ in "?" },
            objectID: { AudioObjectID($0) },
            isRunningOutput: { _ in .value(true) },
        )
        XCTAssertEqual(states, [DroppedHelperState(helper: helper, isRunningOutput: nil)])
    }

    // MARK: - The guard

    /// A helper read that never comes back must hold the same one-read guard
    /// a wedged tapped-process read holds, or every later probe would queue
    /// a further blocked read behind it.
    func testAHelperReadStillRunningRefusesTheNextProbe() {
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let blockingRead: SilentTrackDiagnostics.DroppedHelperProbe = { _ in
            entered.signal()
            release.wait()
            return []
        }
        let diagnostics = SilentTrackDiagnostics(
            probe: { _, _ in .init(processes: [], device: nil) },
            sink: { _, _ in },
            droppedHelpers: [DroppedHelper(pid: 300, name: "Helper")],
            droppedHelperProbe: blockingRead,
        )
        defer { release.signal() }

        XCTAssertTrue(diagnostics.probeAsync(processes, aggregateID: 0, reason: "first", readDroppedHelpers: true))
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success, "precondition: the helper read started")
        XCTAssertFalse(diagnostics.probeAsync(processes, aggregateID: 0, reason: "second"))
    }
}

/// Collects the one reading a test takes, out of the sink's `@Sendable`
/// closure. A second reading over-fulfils the expectation and fails the test.
private final class Heard: @unchecked Sendable {
    private let lock = NSLock()
    private let read: XCTestExpectation
    private var stored: (reason: String, snapshot: SilentTrackDiagnostics.ProbeSnapshot)?

    init(_ read: XCTestExpectation) {
        self.read = read
    }

    var sink: SilentTrackDiagnostics.Sink {
        { [self] reason, outcome in
            guard case let .read(snapshot) = outcome else { return }
            lock.withLock { stored = (reason, snapshot) }
            read.fulfill()
        }
    }

    var reason: String? {
        lock.withLock { stored?.reason }
    }

    func snapshot(_ test: XCTestCase) throws -> SilentTrackDiagnostics.ProbeSnapshot {
        test.wait(for: [read], timeout: 5)
        return try XCTUnwrap(lock.withLock { stored?.snapshot })
    }
}
