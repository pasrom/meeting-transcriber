@testable import AudioTapLib
import CoreAudio
import os
import XCTest

/// A call audio process that connects to Core Audio only after the tap was
/// built gets into the tap by one rebuild on the ordinary restart path (issue
/// #1148), and nothing else causes one. The tap is replaced at the attempt seam
/// and the process list is scripted; watch, coordinator and arbiter are real.
@available(macOS 14.2, *)
final class CallAudioProcessFollowingTests: XCTestCase {
    private static let app = TappedProcess(pid: 1, audioObjectID: 11)
    private static let daemonID = "com.example.daemon"

    /// The scripted process list, and the listener the capture registers on it.
    private final class ProcessList: Sendable {
        private struct State {
            var processes: [AudioProcessObject] = []
            var onChange: (@Sendable () -> Void)?
            var reads = 0
            var subscriptions = 0
        }

        private let state = OSAllocatedUnfairLock(initialState: State())

        var reads: Int {
            state.withLock { $0.reads }
        }

        var subscriptions: Int {
            state.withLock { $0.subscriptions }
        }

        /// Changes the list without telling anyone.
        func set(_ objectIDs: [AudioObjectID]) {
            state.withLock { state in
                state.processes = objectIDs.map { objectID in
                    AudioProcessObject(objectID: objectID, pid: pid_t(objectID), bundleID: CallAudioProcessFollowingTests.daemonID)
                }
            }
        }

        /// The daemon relaunched under the object ID the old one had.
        func relaunch(_ objectID: AudioObjectID, as pid: pid_t) {
            state.withLock { state in
                state.processes = [AudioProcessObject(objectID: objectID, pid: pid, bundleID: CallAudioProcessFollowingTests.daemonID)]
                return state.onChange
            }?()
        }

        func change(to objectIDs: [AudioObjectID]) {
            set(objectIDs)
            state.withLock { $0.onChange }?()
        }

        var lookup: CallAudioProcessLookup {
            CallAudioProcessLookup(bundleIDs: [CallAudioProcessFollowingTests.daemonID]) { [self] in
                state.withLock { state in
                    state.reads += 1
                    return state.processes
                }
            }
        }

        var subscribe: CallAudioProcessWatch.Subscribe {
            { [self] onChange in
                state.withLock { state in
                    state.onChange = onChange
                    state.subscriptions += 1
                }
                return { [self] in
                    state.withLock { state in
                        state.onChange = nil
                        state.subscriptions -= 1
                    }
                }
            }
        }
    }

    private let list = ProcessList()
    private let attempt = ScriptedAppAttempt()

    /// Each attempt builds a tap on the app and whatever the list holds then,
    /// as `translatePIDs` does. `rebuildsTapIt` false leaves the process out
    /// of every tap, which is a tap that never gets hold of it.
    private func makeCapture(rebuildsTapIt: Bool = true, refused: Bool = false) -> AppAudioCapture {
        let lookup = list.lookup
        attempt.build = { attemptsBefore in
            let hal = AppTapSessionHAL(
                stopDevice: { _, _ in }, destroyIOProc: { _, _ in }, destroyAggregate: { _ in }, destroyTap: { _ in },
            )
            let own = [Self.app]
            let session = AppTapSession(
                tapID: AudioObjectID(attemptsBefore + 1), tappedProcesses: rebuildsTapIt ? lookup.adding(to: own) : own,
                refusedProcesses: refused ? lookup.live() : [], hal: hal,
            ) {}
            session.attach(aggregateID: AudioObjectID(attemptsBefore + 101), resolvedSampleRate: 48000)
            return session
        }
        let capture = AppAudioCapture(
            pids: [1], outputFileDescriptor: FileHandle.nullDevice.fileDescriptor,
            attemptBody: { [attempt] in try attempt.run() },
            callAudio: CallAudioProcessWatch(lookup: lookup, subscribe: list.subscribe),
        )
        // Typed local, not a trailing closure, which SwiftFormat mangles here.
        let fastRetry: @Sendable (Int) -> CaptureRestartRetryAction = { $0 < 3 ? .retry(afterSeconds: 0.05) : .giveUp }
        capture.deviceChangeCoordinator = OutputDeviceChangeCoordinator(initialRestartDelay: 0.05, decideRetry: fastRetry)
        return capture
    }

    private func waitForStarts(_ count: Int, line: UInt = #line) {
        wait(until: "attempt \(count)", line: line) { self.attempt.starts >= count }
    }

    private func wait(until what: String, line: UInt = #line, _ condition: @escaping () -> Bool) {
        let met = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
        XCTAssertEqual(XCTWaiter().wait(for: [met], timeout: 10), .completed, "never came: \(what)", line: line)
    }

    private func reasons(_ capture: AppAudioCapture) -> [CaptureEventDetail] {
        capture.eventLog.snapshot().events.map(\.detail)
    }

    func testAProcessThatAppearsLaterIsTappedByOneRebuild() throws {
        let capture = makeCapture()
        try capture.start()
        defer { capture.stop() }
        settle(0.3)
        XCTAssertEqual(attempt.starts, 1, "precondition: nothing to follow yet")

        list.change(to: [90])
        waitForStarts(2)
        // More changes of the list, now with the process in the tap.
        settle(0.3)
        list.change(to: [90])
        settle(0.3)

        XCTAssertEqual(attempt.starts, 2)
        XCTAssertEqual(capture.tapSession?.tappedProcesses.map(\.audioObjectID), [11, 90])
        XCTAssertTrue(capture.isRunning)
        XCTAssertEqual(reasons(capture), [.restart(.callAudioProcessAppeared)])
    }

    /// The case measured on a Mac with no call running: the idle daemon has a
    /// process object already, so the first tap holds it.
    func testAProcessInTheFirstTapIsLeftAlone() throws {
        list.set([90])
        let capture = makeCapture()
        try capture.start()
        defer { capture.stop() }

        settle(0.5)

        XCTAssertEqual(attempt.starts, 1)
        XCTAssertEqual(reasons(capture), [])
    }

    /// Between the tap's own lookup and the listener there is a gap in which
    /// Core Audio reports nothing to anyone. The check at the start closes it.
    func testAProcessThatAppearsBeforeTheListenerIsRegisteredIsStillFollowed() throws {
        let capture = makeCapture()
        let build = attempt.build
        attempt.build = { [list] attemptsBefore in
            defer { list.set([90]) }
            return build(attemptsBefore)
        }
        try capture.start()
        defer { capture.stop() }

        waitForStarts(2)
    }

    /// While a restart runs a change is not acted on, so the end of the restart
    /// has to ask again. Here the process appears after that restart's own
    /// lookup, and no later change of the list comes to the rescue.
    func testAProcessThatAppearsDuringAnotherRestartIsFollowedAfterIt() throws {
        let capture = makeCapture()
        try capture.start()
        defer { capture.stop() }
        settle(0.2)
        let build = attempt.build
        attempt.build = { [list] attemptsBefore in
            defer { if attemptsBefore == 1 { list.set([90]) } }
            return build(attemptsBefore)
        }

        capture.handleOutputDeviceChanged()
        waitForStarts(3)
        settle(0.3)

        XCTAssertEqual(capture.tapSession?.tappedProcesses.map(\.audioObjectID), [11, 90])
        XCTAssertEqual(reasons(capture).suffix(2), [.restart(.outputDeviceChange), .restart(.callAudioProcessAppeared)])
    }

    /// Each rebuild risks the restart wedge (issue #588), so a process that
    /// never gets into the tap may not cause them forever.
    func testRebuildsAreBounded() throws {
        let capture = makeCapture(rebuildsTapIt: false)
        try capture.start()
        defer { capture.stop() }

        list.change(to: [90])
        waitForStarts(1 + AppAudioCapture.maxCallAudioRebuilds)
        settle(0.5)

        XCTAssertEqual(attempt.starts, 1 + AppAudioCapture.maxCallAudioRebuilds)
        XCTAssertTrue(capture.isRunning, "the last tap goes on recording")
        XCTAssertEqual(list.subscriptions, 0, "nothing can act on a change any more")
    }

    /// macOS refused the tap with it in, so a rebuild would only ask again.
    func testARefusedProcessCausesNoRebuild() throws {
        list.set([90])
        let capture = makeCapture(rebuildsTapIt: false, refused: true)
        try capture.start()
        defer { capture.stop() }

        list.change(to: [90])
        settle(0.5)

        XCTAssertEqual(attempt.starts, 1)
    }

    func testARelaunchedProcessWithTheSameObjectIsTappedAnew() throws {
        list.set([90])
        let capture = makeCapture()
        try capture.start()
        defer { capture.stop() }
        wait(until: "the listener") { self.list.subscriptions == 1 }

        list.relaunch(90, as: 91)
        waitForStarts(2)
        settle(0.3)

        XCTAssertEqual(capture.tapSession?.tappedProcesses.map(\.pid), [1, 91])
    }

    func testAfterTheStopNothingIsFollowed() throws {
        let capture = makeCapture()
        try capture.start()
        wait(until: "the listener") { self.list.subscriptions == 1 }

        capture.stop()
        wait(until: "the listener's removal") { self.list.subscriptions == 0 }
        let reads = list.reads
        list.set([90])
        capture.callAudio.check()
        settle(0.3)

        XCTAssertEqual(list.reads, reads, "a stopped watch does not even ask")
        XCTAssertEqual(attempt.starts, 1)
    }

    /// Nearly every recording: no listener, no read.
    func testAnAppWithoutAnEntryIsNotWatched() {
        let watch = CallAudioProcessWatch(
            lookup: CallAudioProcessLookup(bundleIDs: []) { [] },
        ) { _ in
            XCTFail("registered a listener")
            return nil
        }
        watch.start { _ in XCTFail("reported") }
        watch.check()
        settle(0.2)
    }

    /// The first buffer of a tap is announced once per tap: a line per
    /// buffer would be a hundred a second.
    func testOnlyATapsFirstBufferCountsAsItsFirst() {
        let session = AppTapSession(tapID: 0) {}
        XCTAssertTrue(session.noteDelivered())
        XCTAssertFalse(session.noteDelivered())
        XCTAssertTrue(session.hasDelivered)
    }

    /// It is followed by a reading of the tapped processes: whether the daemon
    /// renders the far end is what the first real call has to show.
    func testTheFirstBufferReadsTheTappedProcesses() {
        let read = expectation(description: "read once, under its own reason")
        let daemon = TappedProcess(pid: 90, audioObjectID: 90)
        let diagnostics = SilentTrackDiagnostics(
            probe: { processes, _ in
                XCTAssertEqual(processes, [daemon])
                return SilentTrackDiagnostics.ProbeSnapshot(processes: [], device: nil)
            },
            sink: { reason, _ in
                XCTAssertEqual(reason, "first buffer")
                read.fulfill()
            },
        )
        let capture = AppAudioCapture(
            pids: [1], outputFileDescriptor: nil, attemptBody: { nil },
            callAudio: CallAudioProcessWatch(lookup: list.lookup, subscribe: list.subscribe),
            silentTrackDiagnostics: diagnostics,
        )
        let session = AppTapSession(tapID: 0, tappedProcesses: [daemon]) {}

        capture.noteBuffer(from: session, arrivedAt: mach_absolute_time(), hasAudio: true)
        capture.noteBuffer(from: session, arrivedAt: mach_absolute_time(), hasAudio: true)

        wait(for: [read], timeout: 5)
    }
}
