@testable import AudioTapLib
@preconcurrency import AVFoundation
import CMicInput
import XCTest

/// How a `MicInputSession` ends: nothing reaches the tap block afterwards, the
/// device is given back in order, and a stuck HAL holds nobody up.
@MainActor
final class MicInputTeardownTests: XCTestCase {
    private typealias Device = ScriptedInputHAL

    /// A long callback behind a short one completes two blocks at once. The
    /// second must not run once the teardown gave up the first one's wait.
    func testABlockWaitingBehindTheRunningOneIsDropped() throws {
        let device = ScriptedInputHAL()
        let session = device.makeSession()
        let blocks = TestCounter()
        let entered = DispatchSemaphore(value: 0)
        try session.installTap(format: session.hardwareFormat(deviceUID: nil)) { _, _ in
            blocks.increment()
            entered.signal()
            Thread.sleep(forTimeInterval: 0.1)
        }
        try session.start()
        device.callBack(frames: 100)
        device.callBack(frames: 9600)
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success)

        session.teardown()
        settleEvents(timeout: 0.3)
        XCTAssertEqual(blocks.total, 1)
    }

    func testATeardownStopsBeforeItDestroysAndOffTheMainQueue() throws {
        let device = ScriptedInputHAL()
        let session = try device.startedSession()

        session.teardown()
        session.teardown()
        settleEvents(until: { device.calls.count >= 6 }, timeout: 5)

        XCTAssertEqual(device.calls.suffix(3), [
            .stop(Device.builtIn), .destroyIOProc(Device.builtIn), .stopObserving(Device.builtIn),
        ])
        XCTAssertEqual(device.calls.count, 6, "a second teardown gives nothing back twice")
        XCTAssertFalse(device.stoppedOnMain)
    }

    /// A HAL that does not come back from the stop costs a thread, not the
    /// caller, which is the main queue.
    func testATeardownReturnsWhileTheHALIsStuckInTheStop() throws {
        let device = ScriptedInputHAL()
        let unstick = DispatchSemaphore(value: 0)
        let stuck = expectation(description: "inside AudioDeviceStop")
        device.whileStopping { stuck.fulfill(); unstick.wait() }
        let session = try device.startedSession()

        session.teardown()

        wait(for: [stuck], timeout: 5)
        XCTAssertFalse(device.calls.contains(.destroyIOProc(Device.builtIn)), "the teardown is back already")
        unstick.signal()
        wait(for: [device.released], timeout: 5)
    }

    /// More inputs stuck in their release than the shared pool has threads,
    /// as after a headset that switches over and over on a stuck HAL.
    func testStuckReleasesHoldUpNeitherEachOtherNorTheSharedPool() throws {
        let device = ScriptedInputHAL()
        let unstick = DispatchSemaphore(value: 0)
        let stuck = TestCounter()
        device.whileStopping {
            stuck.increment()
            unstick.wait()
        }
        let count = 100
        defer { (0 ..< count).forEach { _ in unstick.signal() } }
        for _ in 0 ..< count {
            try device.startedSession().teardown()
        }
        settleEvents(until: { stuck.total == count }, timeout: 5)
        XCTAssertEqual(stuck.total, count, "each one is on its way")
        let pool = expectation(description: "the shared pool still runs")
        DispatchQueue.global().async { pool.fulfill() }
        wait(for: [pool], timeout: 5)
    }

    /// The microphone is off before the HAL is asked to take the listeners
    /// back, so one that hangs there does not keep it on.
    func testStuckListenersDoNotKeepTheMicrophoneOn() throws {
        let device = ScriptedInputHAL()
        let unstick = DispatchSemaphore(value: 0)
        defer { unstick.signal() }
        device.whileStoppingToObserve { unstick.wait() }
        try device.startedSession().teardown()
        wait(for: [device.released], timeout: 5)
    }

    func testACallbackAfterTheTeardownDeliversNothing() throws {
        let device = ScriptedInputHAL()
        let log = TapLog()
        let session = try device.startedSession(log: log)
        let gate = device.gate()

        session.teardown()
        XCTAssertNil(MicInputGateEnter(gate), "the gate is shut when the teardown returns")
        device.callBack(frames: 4800)
        settleEvents(timeout: 0.3)

        XCTAssertEqual(log.entries.count, 0)
    }

    /// The recorder opens the track as soon as the stop returned, so a block
    /// still writing then would leave it short, its header not yet final.
    func testATeardownWaitsForTheBlockThatIsRunning() throws {
        let device = ScriptedInputHAL()
        let session = device.makeSession()
        let entered = expectation(description: "the block runs")
        let left = TestFlag()
        try session.installTap(format: session.hardwareFormat(deviceUID: nil)) { _, _ in
            entered.fulfill()
            Thread.sleep(forTimeInterval: 0.1)
            left.set()
        }
        try session.start()
        device.callBack(frames: 4800)
        wait(for: [entered], timeout: 5)

        session.teardown()
        XCTAssertTrue(left.isSet, "the teardown returned while the block was running")
    }

    /// The block holds the handler while it runs; if that was the last
    /// reference, the handler's deinit stops the session from in here.
    func testATeardownFromInsideTheBlockDoesNotWaitForItself() throws {
        let device = ScriptedInputHAL()
        let session = device.makeSession()
        let took = expectation(description: "torn down")
        try session.installTap(format: session.hardwareFormat(deviceUID: nil)) { [weak session] _, _ in
            let start = Date()
            session?.teardown()
            XCTAssertLessThan(Date().timeIntervalSince(start), MicInputSession.teardownTimeout / 2)
            took.fulfill()
        }
        try session.start()
        device.callBack(frames: 4800)
        wait(for: [took, device.released], timeout: 5)
    }

    /// The same from `finish`, which the handler's deinit goes through. It
    /// cannot wait for what is left, so nobody may get that after it.
    func testAFinishFromInsideTheBlockHandsOnNothingMore() throws {
        let device = ScriptedInputHAL()
        let session = device.makeSession()
        let blocks = TestCounter()
        try session.installTap(format: session.hardwareFormat(deviceUID: nil)) { [weak session] _, _ in
            blocks.increment()
            session?.finish()
        }
        try session.start()
        device.callBack(frames: 100)
        device.callBack(frames: 9600)
        wait(for: [device.released], timeout: 5)
        settleEvents(timeout: 0.3)
        XCTAssertEqual(blocks.total, 1)
    }

    /// Past its bound the stop goes on, and the file is closed by the time a
    /// stuck write comes back.
    func testWhatIsLeftAfterAFinishThatGaveUpIsDropped() throws {
        let device = ScriptedInputHAL()
        let session = device.makeSession()
        let blocks = TestCounter()
        let goOn = DispatchSemaphore(value: 0)
        try session.installTap(format: session.hardwareFormat(deviceUID: nil)) { _, _ in
            blocks.increment()
            goOn.wait()
        }
        try session.start()
        device.callBack(frames: 4800)
        settleEvents(until: { blocks.total == 1 }, timeout: 5)
        device.callBack(frames: 9600)

        session.finish()
        for _ in 0 ..< 5 {
            goOn.signal()
        }
        settleEvents(timeout: 0.3)
        XCTAssertEqual(blocks.total, 1)
    }

    /// The block holds the capture and with it the open file; the ring, the
    /// thread and the session must not keep either alive.
    func testATeardownLetsGoOfTheTapBlock() throws {
        final class Held: Sendable {}
        let device = ScriptedInputHAL()
        let session = device.makeSession()
        weak var held: Held?
        try autoreleasepool {
            let object = Held()
            held = object
            try session.installTap(format: session.hardwareFormat(deviceUID: nil)) { _, _ in _ = object }
        }
        try session.start()
        XCTAssertNotNil(held)

        session.teardown()
        settleEvents(until: { held == nil }, timeout: 5)
        XCTAssertNil(held)
    }

    func testAChangeReportedOnItsWayDoesNotOutliveTheTeardown() throws {
        let device = ScriptedInputHAL()
        let session = try device.startedSession()
        let reports = TestCounter()
        session.onConfigurationChange = { reports.increment() }
        device.raise(.stoppedAbnormally, on: Device.builtIn)
        // Without running the main queue, where the report now waits.
        Thread.sleep(forTimeInterval: 0.2)
        session.teardown()
        settleEvents()
        XCTAssertEqual(reports.total, 0)
    }
}
