@testable import AudioTapLib
import CoreAudio
import os
import XCTest

/// Each decision point of the app capture records its event in the
/// recording's capture event log (issue #1108). The tap is replaced at the
/// attempt seam; the restart path, the coordinator and the arbiter are real.
@available(macOS 14.2, *)
final class AppCaptureEventTests: XCTestCase {
    private func makeCapture(
        _ attempt: ScriptedAppAttempt, retries: Int = 1,
        reads: OSAllocatedUnfairLock<Int> = OSAllocatedUnfairLock(initialState: 0),
    ) -> AppAudioCapture {
        let readUID: @Sendable () -> String? = {
            reads.withLock { $0 += 1 }
            return "speakers"
        }
        let capture = AppAudioCapture(
            pids: [1], outputFileDescriptor: FileHandle.nullDevice.fileDescriptor,
            attemptBody: { try attempt.run() }, readDefaultOutputUID: readUID,
        )
        // Typed local, not a trailing closure: SwiftFormat restyles a labelled
        // closure argument into a trailing one and mangles the call.
        let fastRetry: @Sendable (Int) -> CaptureRestartRetryAction = { attemptsSoFar in
            attemptsSoFar < retries ? .retry(afterSeconds: 0.05) : .giveUp
        }
        capture.deviceChangeCoordinator = OutputDeviceChangeCoordinator(
            initialRestartDelay: 0.05, decideRetry: fastRetry,
        )
        return capture
    }

    private func kinds(_ capture: AppAudioCapture) -> [String] {
        let events = capture.eventLog.snapshot().events
        XCTAssertTrue(events.allSatisfy { $0.channel == .app }, "the app capture records on its own channel")
        return events.map(\.detail.kind)
    }

    func testAnOutputDeviceChangeIsRecordedThenTheRestartItCauses() throws {
        let attempt = ScriptedAppAttempt()
        let capture = makeCapture(attempt)
        try capture.start()
        defer { capture.stop() }

        capture.handleOutputDeviceChanged()

        XCTAssertEqual(kinds(capture), ["outputDeviceChange", "restart"])
        XCTAssertEqual(capture.eventLog.snapshot().events.last?.detail, .restart(.outputDeviceChange))
    }

    /// The listener hands a change of the default output on, is registered
    /// once, and stopping removes it once.
    func testTheOutputDeviceListenerIsRegisteredAndRemovedOnce() throws {
        let outputUID: @Sendable () -> String? = { "test-output" }
        // No attempt, as in production: one that stands in turns the listener off.
        let capture = AppAudioCapture(
            pids: [],
            outputFileDescriptor: FileHandle.nullDevice.fileDescriptor,
            attemptBody: nil,
            readDefaultOutputUID: outputUID,
        )
        let registrations = OSAllocatedUnfairLock<[@Sendable () -> Void]>(initialState: [])
        let removals = TestCounter()
        let register: (@escaping @Sendable () -> Void) -> (@Sendable () -> Void)? = { listener in
            registrations.withLock { $0.append(listener) }
            return { removals.increment() }
        }

        capture.installOutputDeviceChangeListener(register: register)
        capture.installOutputDeviceChangeListener(register: register)
        XCTAssertEqual(registrations.withLock(\.count), 1)
        try XCTUnwrap(registrations.withLock(\.first))()
        XCTAssertEqual(kinds(capture), ["outputDeviceChange"])

        capture.stop()
        capture.stop()
        XCTAssertEqual(removals.total, 1)
    }

    /// A change while nothing is capturing is still a change, and restarts
    /// nothing.
    func testAnOutputDeviceChangeWhileStoppedIsRecordedWithoutARestart() {
        let capture = makeCapture(ScriptedAppAttempt())

        capture.handleOutputDeviceChanged()

        XCTAssertEqual(kinds(capture), ["outputDeviceChange"])
    }

    /// A failed attempt tried again is a restart for the reason `retry`, as
    /// on the microphone.
    func testEachRetryOfAFailedRestartIsRecorded() throws {
        let attempt = ScriptedAppAttempt()
        // A tap at a real rate: one at rate 0 counts as a failed attempt.
        attempt.build = { attemptsBefore in
            let noHAL = AppTapSessionHAL(
                stopDevice: { _, _ in }, destroyIOProc: { _, _ in }, destroyAggregate: { _ in }, destroyTap: { _ in },
            )
            let session = AppTapSession(tapID: AudioObjectID(attemptsBefore + 1), hal: noHAL) {}
            session.attach(aggregateID: AudioObjectID(attemptsBefore + 101), resolvedSampleRate: 48000)
            return session
        }
        let capture = makeCapture(attempt, retries: 3)
        try capture.start()
        defer { capture.stop() }
        attempt.failuresLeft = 2

        capture.handleOutputDeviceChanged()
        let deadline = Date().addingTimeInterval(5)
        while attempt.starts < 4 || capture.deviceChangeCoordinator.state != .idle, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }

        XCTAssertEqual(attempt.starts, 4, "precondition: start, then two failed attempts and one that came up")
        XCTAssertEqual(capture.eventLog.snapshot().events.map(\.detail).dropFirst(), [
            .restart(.outputDeviceChange), .restart(.retry), .restart(.retry),
        ])
    }

    /// An attempt that came up at rate 0 is retried too, through a stop.
    func testARetryAfterARateZeroStartIsRecorded() throws {
        let attempt = ScriptedAppAttempt()
        let capture = makeCapture(attempt)
        try capture.start()

        capture.handleOutputDeviceChanged()
        let deadline = Date().addingTimeInterval(5)
        while attempt.starts < 3 || capture.deviceChangeCoordinator.state != .idle, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        defer { capture.stop() }

        XCTAssertEqual(attempt.starts, 3, "precondition: start, the restart and its one retry")
        XCTAssertEqual(capture.eventLog.snapshot().events.map(\.detail).dropFirst(), [
            .restart(.outputDeviceChange), .restart(.retry),
        ])
    }

    func testARestartThatNeverReturnsIsRecordedAsAGiveUp() throws {
        let attempt = ScriptedAppAttempt()
        let capture = makeCapture(attempt)
        defer { attempt.release() }
        let gaveUp = expectation(description: "give-up reported")
        capture.onGiveUp = { gaveUp.fulfill() }
        try capture.start()
        attempt.shouldWedge = true

        capture.handleOutputDeviceChanged()
        wait(for: [gaveUp], timeout: RestartArbiter.attemptTimeout + 5)

        XCTAssertEqual(capture.eventLog.snapshot().events.last?.detail, .giveUp)
    }

    func testARestartWhoseRetriesRunOutIsRecordedAsAGiveUp() throws {
        let attempt = ScriptedAppAttempt()
        let capture = makeCapture(attempt)
        let gaveUp = expectation(description: "give-up reported")
        capture.onGiveUp = { gaveUp.fulfill() }
        try capture.start()
        attempt.shouldFail = true

        capture.handleOutputDeviceChanged()
        wait(for: [gaveUp], timeout: 10)

        XCTAssertEqual(kinds(capture).filter { $0 == "giveUp" }.count, 1)
    }

    /// The resampler is rebuilt when the input rate changes, not for the
    /// first buffer and not for every buffer at the same rate.
    func testAResamplerRebuiltForANewRateIsRecordedWithBothRates() {
        let capture = makeCapture(ScriptedAppAttempt())
        // A descriptor that takes writes: the null device's handle has none.
        let fd = open("/dev/null", O_WRONLY)
        defer { close(fd) }
        let second = [Float](repeating: 0.1, count: 4800)
        for rate in [48000, 48000, 24000, 24000] {
            capture.resampleForwardAndWrite(
                fd: fd, interleaved: second, inputRate: rate, inputChannels: 1, times: AppBufferTimes(
                    stamped: mach_absolute_time(),
                    arrived: mach_absolute_time(),
                ),
            )
        }

        XCTAssertEqual(
            capture.eventLog.snapshot().events.map(\.detail),
            [.resamplerRebuilt(rateBefore: 48000, rateAfter: 24000)],
        )
    }

    /// While capturing, the change names the device it moved to.
    func testAnOutputDeviceChangeWhileCapturingReadsTheNewDevice() throws {
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let capture = makeCapture(ScriptedAppAttempt(), reads: reads)
        try capture.start()
        defer { capture.stop() }

        capture.handleOutputDeviceChanged()

        XCTAssertEqual(reads.withLock { $0 }, 1)
        XCTAssertEqual(
            capture.eventLog.snapshot().events.first?.detail,
            .outputDeviceChange(deviceBefore: nil, deviceAfter: capture.eventLog.deviceToken(forUID: "speakers")),
        )
    }

    /// An attempt in flight may be wedged inside coreaudiod (#588): the change
    /// is recorded, but nothing reads the device behind it on the main queue.
    func testAnOutputDeviceChangeDuringAWedgedAttemptIsRecordedWithoutAHALRead() throws {
        let attempt = ScriptedAppAttempt()
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let capture = makeCapture(attempt, reads: reads)
        defer { attempt.release() }
        try capture.start()
        attempt.shouldWedge = true
        capture.handleOutputDeviceChanged()
        let deadline = Date().addingTimeInterval(5)
        while capture.restartArbiter.withLock({ $0.mayReadDeviceState }), Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertFalse(capture.restartArbiter.withLock { $0.mayReadDeviceState }, "precondition: an attempt is in flight")
        let readsBefore = reads.withLock { $0 }

        capture.handleOutputDeviceChanged()

        XCTAssertEqual(reads.withLock { $0 }, readsBefore)
        guard case let .outputDeviceChange(_, after)? = capture.eventLog.snapshot().events.last?.detail else {
            XCTFail("the change is recorded all the same")
            return
        }
        XCTAssertNil(after)
    }

    func testAnOutputDeviceChangeAfterAGiveUpIsRecordedWithoutAHALRead() throws {
        let attempt = ScriptedAppAttempt()
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let capture = makeCapture(attempt, reads: reads)
        let gaveUp = expectation(description: "give-up reported")
        capture.onGiveUp = { gaveUp.fulfill() }
        try capture.start()
        attempt.shouldFail = true
        capture.handleOutputDeviceChanged()
        wait(for: [gaveUp], timeout: 10)
        let readsBefore = reads.withLock { $0 }

        capture.handleOutputDeviceChanged()

        XCTAssertEqual(reads.withLock { $0 }, readsBefore)
        guard case let .outputDeviceChange(_, after)? = capture.eventLog.snapshot().events.last?.detail else {
            XCTFail("the change is recorded all the same")
            return
        }
        XCTAssertNil(after)
    }

    /// `makeAppCapture` builds the capture on the log it is handed.
    func testMakeAppCaptureBuildsTheCaptureOnTheLogItIsGiven() {
        let log = CaptureEventLog()
        let config = AudioCaptureConfiguration(
            pids: [1], appOutputURL: nil, micOutputURL: nil, sampleRate: 48000, channels: 2,
        )
        let capture = AudioCaptureSession.makeAppCapture(
            config, fileDescriptor: FileHandle.nullDevice.fileDescriptor, attemptBody: { nil }, eventLog: log,
        )

        capture.handleOutputDeviceChanged()

        XCTAssertEqual(log.snapshot().events.map(\.detail.kind), ["outputDeviceChange"])
    }
}
