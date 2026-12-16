@testable import AudioTapLib
@preconcurrency import AVFoundation
import os
import XCTest

/// Each decision point of the microphone capture records its event in the
/// recording's capture event log (issue #1108). Driven through the real
/// handler on scripted engines and a manual clock, so an event appears only
/// if the path that decides it ran.
@MainActor
final class MicCaptureEventTests: XCTestCase {
    private typealias Policy = MicCaptureProgressPolicy

    private var harness = MicWatchdogHarness()

    override func setUp() {
        super.setUp()
        harness = MicWatchdogHarness()
    }

    override func tearDown() {
        harness.tearDown()
        super.tearDown()
    }

    /// Padding left out unless asked for: a restart before the first buffer
    /// bridges the wait since the start, which in real time on a loaded
    /// machine may or may not pass the padding threshold.
    private func details(_ handler: MicCaptureHandler, padding: Bool = false) -> [CaptureEventDetail] {
        let events = handler.eventLog.snapshot().events
        XCTAssertTrue(events.allSatisfy { $0.channel == .mic }, "the microphone records on its own channel")
        return events.map(\.detail).filter { detail in
            guard !padding, case .silencePadding = detail else { return true }
            return false
        }
    }

    private func paddings(_ handler: MicCaptureHandler) -> [Double] {
        details(handler, padding: true).compactMap { detail -> Double? in
            guard case let .silencePadding(seconds) = detail else { return nil }
            return seconds
        }
    }

    private func restartReasons(_ handler: MicCaptureHandler) -> [CaptureRestartReason] {
        details(handler).compactMap { detail in
            guard case let .restart(reason) = detail else { return nil }
            return reason
        }
    }

    func testTheFirstEngineIsRecordedWithItsRate() throws {
        let handler = try harness.makeHandler()

        XCTAssertEqual(details(handler), [.engineStart(sampleRate: 48000)])
    }

    func testAConfigurationChangeIsRecordedThenItsRestartThenTheNewEngine() throws {
        let handler = try harness.makeHandler()

        harness.postConfigChange(handler)
        settle(handler)

        XCTAssertEqual(details(handler), [
            .engineStart(sampleRate: 48000),
            .configurationChange,
            .restart(.configurationChange),
            .engineStart(sampleRate: 48000),
        ])
    }

    /// A pinned engine that the change left as it started is kept: the change
    /// is recorded, no restart.
    func testAConfigurationChangeThatKeepsThePinnedEngineIsRecordedWithoutARestart() throws {
        let handler = try harness.makeHandler()
        let engine = try XCTUnwrap(harness.sessions.first)
        engine.configurationReading = MicConfigurationChangeReading(
            atStart: MicEngineConfiguration(deviceID: 7, sampleRate: 48000, channelCount: 1),
            now: MicEngineConfiguration(deviceID: 7, sampleRate: 48000, channelCount: 1),
            isRunning: true, pinnedDevicePresent: true,
        )

        harness.postConfigChange(handler)
        settle(handler)

        XCTAssertEqual(details(handler), [.engineStart(sampleRate: 48000), .configurationChange])
    }

    func testADefaultInputChangeIsRecordedWithItsRestart() throws {
        let handler = try harness.makeHandler()

        handler.handleDefaultInputDeviceChanged()
        settle(handler)

        let recorded = details(handler)
        guard recorded.count == 4, case .defaultInputChange = recorded[1] else {
            XCTFail("the change is recorded before the restart it causes: \(recorded)")
            return
        }
        XCTAssertEqual(recorded[2], .restart(.defaultInputChange))
    }

    func testAProgressDeadlineRebuildIsRecordedAsSuch() throws {
        let handler = try harness.makeHandler()

        harness.clock.advance(by: Policy.firstBufferDeadline) { settle(handler) }

        XCTAssertEqual(restartReasons(handler), [.progressDeadlineRebuild])
    }

    func testAStallAndTheRevivalAfterItAreRecorded() throws {
        let handler = try harness.makeHandler()
        harness.clock.advance(by: 120) { settle(handler) }
        XCTAssertEqual(details(handler).last, .stall)

        handler.handleDeviceChange()
        settle(handler)

        XCTAssertEqual(restartReasons(handler).last, .revival)
    }

    /// A rebuild whose attempts keep failing until the budget is spent
    /// returns to the stall from the retry path instead of giving up; that is
    /// a stall too.
    func testARebuildThatFailsBackIntoTheStallIsRecordedAsAStall() throws {
        harness.factory.script(Array(repeating: { $0.shouldThrow = true }, count: 200))
        let handler = try harness.makeHandler()

        harness.clock.advance(by: 3600) { settle(handler) }

        XCTAssertEqual(harness.stalls.count, 1, "precondition")
        XCTAssertEqual(details(handler).filter { $0 == .stall }.count, 1)
        XCTAssertTrue(restartReasons(handler).contains(.retry), "the failed attempts were retried")
    }

    func testAFailedRestartIsRetriedAndTheRetryIsRecorded() throws {
        harness.factory.script([{ $0.shouldThrow = true }])
        let handler = try harness.makeHandler()

        handler.handleDeviceChange()
        settle(handler)
        harness.clock.advance(by: CaptureRestartRetryPolicy.baseBackoff) { settle(handler) }

        XCTAssertEqual(restartReasons(handler), [.defaultInputChange, .retry])
    }

    func testARestartThatNeverReturnsIsRecordedAsAGiveUp() throws {
        harness.factory.script([{ $0.shouldWedge = true }])
        let handler = try harness.makeHandler()

        handler.handleDeviceChange()
        waitForSessions(harness.factory, count: 2)
        try wait(for: [XCTUnwrap(harness.sessions.last).entered], timeout: 5)
        settle(handler, drainingRestartQueue: false)
        harness.clock.advance(by: RestartArbiter.attemptTimeout) { settle(handler, drainingRestartQueue: false) }

        XCTAssertEqual(harness.gaveUp, 1, "precondition")
        XCTAssertEqual(details(handler).last, .giveUp)
    }

    func testARestartWhoseRetriesRunOutIsRecordedAsAGiveUp() throws {
        harness.factory.script(Array(
            repeating: { $0.shouldThrow = true }, count: CaptureRestartRetryPolicy.maxAttempts + 1,
        ))
        let handler = try harness.makeHandler()

        handler.handleDeviceChange()
        settle(handler)
        harness.clock.advance(by: 30) { settle(handler) }

        XCTAssertEqual(harness.gaveUp, 1, "precondition")
        XCTAssertEqual(details(handler).filter { $0 == .giveUp }.count, 1)
    }

    /// A configured microphone the unit did not take: the start records that
    /// the recording is on the system default, with the reason.
    func testAPinTheEngineDidNotTakeIsRecordedAtTheStart() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pin-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let session = ScriptedMicSession()
        session.pinOutcome = .set(uid: "configured", requested: 7, status: -50, actual: nil)
        let makeSession: () -> any MicEngineSessionProviding = { session }
        let handler = MicCaptureHandler(outputURL: url, sessionFactory: makeSession)
        defer { handler.stop() }

        try handler.start(deviceUID: "configured")

        XCTAssertEqual(details(handler), [.pinnedDeviceUnavailable(.refused), .engineStart(sampleRate: 48000)])
    }

    /// A restart whose configured device is gone falls back to the system
    /// default before its engine is built.
    func testARestartAwayFromAVanishedConfiguredDeviceIsRecorded() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("gone-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let factory = harness.factory
        let makeSession: () -> any MicEngineSessionProviding = { factory.make() }
        let handler = MicCaptureHandler(outputURL: url, sessionFactory: makeSession)
        defer { handler.stop() }
        try handler.start(deviceUID: "no-such-device-\(UUID().uuidString)")

        handler.handleDeviceChange()
        settle(handler)

        XCTAssertEqual(details(handler), [
            .engineStart(sampleRate: 48000),
            .restart(.defaultInputChange),
            .pinnedDeviceUnavailable(.absent),
            .engineStart(sampleRate: 48000),
        ])
    }

    /// During an outage every restart falls back to the system default, but
    /// the log says so once, not at every restart.
    func testRepeatedRestartsDuringAnOutageRecordTheUnavailablePinOnce() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("outage-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let factory = harness.factory
        let makeSession: () -> any MicEngineSessionProviding = { factory.make() }
        let handler = MicCaptureHandler(outputURL: url, sessionFactory: makeSession)
        defer { handler.stop() }
        try handler.start(deviceUID: "no-such-device-\(UUID().uuidString)")

        for _ in 0 ..< 3 {
            handler.handleDeviceChange()
            settle(handler)
        }

        XCTAssertEqual(restartReasons(handler).count, 3, "precondition: three restarts")
        XCTAssertEqual(details(handler).filter { $0 == .pinnedDeviceUnavailable(.absent) }.count, 1)
    }

    /// Through the handler: a restart whose engine took the configured
    /// microphone ends the outage, so the next fallback is told again.
    func testAPinThatTookBetweenTwoOutagesLetsTheSecondBeRecorded() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("retake-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let factory = harness.factory
        factory.script([
            { _ in },
            { $0.pinOutcome = .set(uid: "configured", requested: 7, status: noErr, actual: 7) },
        ])
        let makeSession: () -> any MicEngineSessionProviding = { factory.make() }
        let handler = MicCaptureHandler(outputURL: url, sessionFactory: makeSession)
        defer { handler.stop() }
        try handler.start(deviceUID: "no-such-device-\(UUID().uuidString)")

        for _ in 0 ..< 3 {
            handler.handleDeviceChange()
            settle(handler)
        }

        XCTAssertEqual(details(handler).filter { $0 == .pinnedDeviceUnavailable(.absent) }.count, 2)
    }

    /// A pin failure is told once while it lasts, and anew once the
    /// configured microphone took in between, or when the reason changes.
    func testAPinFailureIsReportedOnceUntilThePinTakesAgain() {
        var report = MicPinReport()

        XCTAssertEqual(report.report(.absent), .absent)
        XCTAssertNil(report.report(.absent), "the same outage")
        XCTAssertEqual(report.report(.refused), .refused, "another reason")
        report.pinTook()
        XCTAssertEqual(report.report(.refused), .refused, "a new outage after the pin took")
    }

    /// A gap between two buffers is padded with silence, recorded with its
    /// length at the track position where it starts.
    func testAPaddedGapIsRecordedWithItsLengthAndTrackPosition() throws {
        let handler = try harness.makeHandler()
        let engine = try XCTUnwrap(harness.sessions.first)
        try engine.deliver(hostTime: harness.hostTime(secondsAgo: 2))

        engine.deliver()

        let padding = paddings(handler)
        XCTAssertEqual(padding.count, 1)
        XCTAssertEqual(try XCTUnwrap(padding.first), 2, accuracy: 0.2)
        let event = try XCTUnwrap(handler.eventLog.snapshot().events.last)
        XCTAssertEqual(try XCTUnwrap(event.trackSeconds), 480 / 48000, accuracy: 0.001, "after the first buffer")
    }

    /// A revival bridges the stall on the restart queue before its engine
    /// comes up; that bridge is padding too.
    func testTheRevivalBridgeIsRecordedAsPadding() throws {
        let handler = try harness.makeHandler()
        try XCTUnwrap(harness.sessions.first).deliver(hostTime: harness.hostTime(secondsAgo: 60))
        harness.clock.advance(by: 120) { settle(handler) }

        handler.handleDeviceChange()
        settle(handler)

        let padding = paddings(handler)
        XCTAssertEqual(padding.count, 1)
        XCTAssertGreaterThan(try XCTUnwrap(padding.first), 50)
    }

    /// Only a change of state is recorded, at the track position it applies
    /// from.
    func testAMuteToggleIsRecordedOncePerChange() throws {
        let handler = try harness.makeHandler()

        handler.setMuted(true)
        handler.setMuted(true)
        handler.setMuted(false)

        XCTAssertEqual(details(handler), [
            .engineStart(sampleRate: 48000), .muteToggled(muted: true), .muteToggled(muted: false),
        ])
    }

    // MARK: - What a late or wedged path may not do

    /// Once a stop took the bridge's padding, a chunk that finishes later
    /// adds nothing, so the padding is recorded exactly once.
    func testAStopClosesTheBridgesPaddingForGood() throws {
        let gate = TimelineBridgeGate()
        gate.noteBridged(frames: 16000, startingAt: 1)

        let taken = try XCTUnwrap(gate.takeBridged(closing: true))
        gate.noteBridged(frames: 16000, startingAt: 1)

        XCTAssertEqual(taken.frames, 16000)
        XCTAssertNil(gate.takeBridged(closing: false), "a chunk that finished after the stop's record")
    }

    /// The bridge ending on its own leaves the gate open for the next one.
    func testABridgeThatEndsByItselfLeavesTheGateOpen() throws {
        let gate = TimelineBridgeGate()
        gate.noteBridged(frames: 16000, startingAt: 1)
        XCTAssertNotNil(gate.takeBridged(closing: false))

        gate.noteBridged(frames: 8000, startingAt: 5)

        XCTAssertEqual(try XCTUnwrap(gate.takeBridged(closing: false)).frames, 8000)
    }

    /// A registrar whose UID read is counted, so a test sees whether the
    /// default-input change went to the HAL at all.
    private func countingRegistrar(_ reads: OSAllocatedUnfairLock<Int>) -> DefaultInputListenerRegistrar {
        var registrar = DefaultInputListenerRegistrar.system
        registrar.readDefaultInputUID = {
            reads.withLock { $0 += 1 }
            return "headset"
        }
        return registrar
    }

    func testADefaultInputChangeWhileCapturingReadsTheNewDevice() throws {
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let handler = try harness.makeHandler(inputListenerRegistrar: countingRegistrar(reads))

        handler.handleDefaultInputDeviceChanged()
        settle(handler)

        XCTAssertEqual(reads.withLock { $0 }, 1)
        XCTAssertTrue(details(handler).contains(
            .defaultInputChange(deviceBefore: nil, deviceAfter: handler.eventLog.deviceToken(forUID: "headset")),
        ))
    }

    /// An attempt in flight may be wedged inside the HAL (#588): the change is
    /// recorded, but nothing reads the device behind it.
    func testADefaultInputChangeDuringAWedgedAttemptIsRecordedWithoutAHALRead() throws {
        let reads = OSAllocatedUnfairLock(initialState: 0)
        harness.factory.script([{ $0.shouldWedge = true }])
        let handler = try harness.makeHandler(inputListenerRegistrar: countingRegistrar(reads))
        handler.handleDeviceChange()
        waitForSessions(harness.factory, count: 2)
        try wait(for: [XCTUnwrap(harness.sessions.last).entered], timeout: 5)

        handler.handleDefaultInputDeviceChanged()
        settle(handler, drainingRestartQueue: false)

        XCTAssertEqual(reads.withLock { $0 }, 0)
        XCTAssertTrue(details(handler).contains(.defaultInputChange(deviceBefore: nil, deviceAfter: nil)))
    }

    func testADefaultInputChangeAfterAGiveUpIsRecordedWithoutAHALRead() throws {
        let reads = OSAllocatedUnfairLock(initialState: 0)
        harness.factory.script([{ $0.shouldWedge = true }])
        let handler = try harness.makeHandler(inputListenerRegistrar: countingRegistrar(reads))
        handler.handleDeviceChange()
        waitForSessions(harness.factory, count: 2)
        try wait(for: [XCTUnwrap(harness.sessions.last).entered], timeout: 5)
        settle(handler, drainingRestartQueue: false)
        harness.clock.advance(by: RestartArbiter.attemptTimeout) { settle(handler, drainingRestartQueue: false) }
        XCTAssertEqual(harness.gaveUp, 1, "precondition")

        handler.handleDefaultInputDeviceChanged()

        XCTAssertEqual(reads.withLock { $0 }, 0)
        XCTAssertEqual(details(handler).last, .defaultInputChange(deviceBefore: nil, deviceAfter: nil))
    }

    /// A first start that comes back after its deadline gave up records no
    /// pin outcome: the recording already went on without it.
    func testAPinOutcomeAfterTheFirstStartGaveUpIsNotRecorded() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("late-pin-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let session = ScriptedMicSession()
        session.shouldWedge = true
        session.pinOutcome = .set(uid: "configured", requested: 7, status: -50, actual: nil)
        let makeSession: () -> any MicEngineSessionProviding = { session }
        // Gives up once the attempt is inside the call that wedges, past its
        // first check, so it is the pin outcome that has to be held back.
        let giveUpInsideTheCall: @Sendable (DispatchGroup, TimeInterval) -> Bool = { _, _ in
            XCTWaiter().wait(for: [session.entered], timeout: 5)
            return false
        }
        let handler = MicCaptureHandler(
            outputURL: url, sessionFactory: makeSession, awaitFirstStart: giveUpInsideTheCall,
        )
        XCTAssertThrowsError(try handler.start(deviceUID: "configured"))

        session.release()
        handler.restartQueue.sync {}

        XCTAssertEqual(details(handler), [])
    }

    /// Nor does a restart attempt that comes back after the stop.
    func testAPinOutcomeAfterTheStopIsNotRecorded() throws {
        harness.factory.script([{ session in
            session.shouldWedge = true
            session.pinOutcome = .set(uid: "configured", requested: 7, status: -50, actual: nil)
        }])
        let handler = try harness.makeHandler()
        handler.handleDeviceChange()
        waitForSessions(harness.factory, count: 2)
        let wedged = try XCTUnwrap(harness.sessions.last)
        wait(for: [wedged.entered], timeout: 5)

        handler.stop()
        wedged.release()
        handler.restartQueue.sync {}

        XCTAssertFalse(details(handler).contains(.pinnedDeviceUnavailable(.refused)))
    }
}
