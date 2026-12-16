@testable import AudioTapLib
import Foundation
import os
import XCTest

final class CaptureEventLogTests: XCTestCase {
    private func event(_ seconds: Double) -> CaptureEvent {
        CaptureEvent(channel: .mic, detail: .stall, wallSeconds: seconds, trackSeconds: nil)
    }

    func testARingBelowCapacityKeepsEveryEventInOrder() {
        var ring = CaptureEventRing(capacity: 3)
        ring.append(event(1))
        ring.append(event(2))

        XCTAssertEqual(ring.ordered.map(\.wallSeconds), [1, 2])
        XCTAssertEqual(ring.dropped, 0)
    }

    func testAFullRingDropsTheOldestAndCountsIt() {
        var ring = CaptureEventRing(capacity: 3)
        for second in 1 ... 7 {
            ring.append(event(Double(second)))
        }

        XCTAssertEqual(ring.ordered.map(\.wallSeconds), [5, 6, 7])
        XCTAssertEqual(ring.dropped, 4)
    }

    func testEventsAreTimedFromTheLogsCreation() {
        let now = OSAllocatedUnfairLock(initialState: 100.0)
        let log = CaptureEventLog(capacity: 10) { now.withLock { $0 } }
        now.withLock { $0 = 102.5 }

        log.record(.app, .giveUp)
        log.record(.mic, .muteToggled(muted: true), trackSeconds: 2)

        XCTAssertEqual(log.snapshot(), CaptureEventLogSnapshot(events: [
            CaptureEvent(channel: .app, detail: .giveUp, wallSeconds: 2.5, trackSeconds: nil),
            CaptureEvent(channel: .mic, detail: .muteToggled(muted: true), wallSeconds: 2.5, trackSeconds: 2),
        ], dropped: 0))
    }

    func testTheDefaultLogIsBoundedAtTwoHundred() {
        let log = CaptureEventLog()
        for _ in 0 ..< 250 {
            log.record(.mic, .configurationChange)
        }

        let snapshot = log.snapshot()
        XCTAssertEqual(snapshot.events.count, 200)
        XCTAssertEqual(snapshot.dropped, 50)
    }

    /// A Bluetooth UID carries the MAC address, so the token must not carry
    /// any of the UID, must tell two devices apart within one recording, and
    /// must not match the token another recording gives the same device.
    func testDeviceTokensHideTheUIDAndAreStableOnlyWithinOneLog() throws {
        let uid = "AC-3E-B1-55-0F-2A:input"
        let log = CaptureEventLog()
        let token = try XCTUnwrap(log.deviceToken(forUID: uid))

        XCTAssertFalse(token.contains("AC"))
        XCTAssertFalse(token.lowercased().contains("3e-b1"))
        XCTAssertEqual(log.deviceToken(forUID: uid), token)
        XCTAssertNotEqual(log.deviceToken(forUID: "BuiltInMicrophoneDevice"), token)
        XCTAssertNotEqual(CaptureEventLog().deviceToken(forUID: uid), token)
        XCTAssertNil(log.deviceToken(forUID: nil))
    }

    func testADeviceChangeNamesTheDeviceSeenLastAsBefore() {
        let log = CaptureEventLog()
        log.noteCurrentDevice(.app) { "speakers" }
        log.recordDeviceChange(.app) { "headset" }
        log.recordDeviceChange(.app) { nil }
        log.recordDeviceChange(.mic) { "headset" }

        let speakers = log.deviceToken(forUID: "speakers")
        let headset = log.deviceToken(forUID: "headset")
        XCTAssertEqual(log.snapshot().events.map(\.detail), [
            .outputDeviceChange(deviceBefore: speakers, deviceAfter: headset),
            .outputDeviceChange(deviceBefore: headset, deviceAfter: nil),
            .defaultInputChange(deviceBefore: nil, deviceAfter: headset),
        ])
    }

    /// A sealed log takes nothing, device changes included, and keeps what
    /// it had; `begin()` opens it again, empty and timed from then.
    func testASealedLogTakesNothingUntilItBeginsAgain() {
        let now = OSAllocatedUnfairLock(initialState: 100.0)
        let log = CaptureEventLog(capacity: 10) { now.withLock { $0 } }
        log.record(.mic, .stall)

        log.seal()
        log.record(.mic, .giveUp)
        log.recordDeviceChange(.app) { "headset" }
        XCTAssertEqual(log.snapshot().events.map(\.detail), [.stall])

        now.withLock { $0 = 130 }
        log.begin()
        log.record(.app, .giveUp)
        XCTAssertEqual(log.snapshot(), CaptureEventLogSnapshot(events: [
            CaptureEvent(channel: .app, detail: .giveUp, wallSeconds: 0, trackSeconds: nil),
        ], dropped: 0))
    }

    /// The version moves with every event and every `begin()`, and the
    /// snapshot carries it, so a reader can skip a copy when it did not move.
    func testTheVersionMovesWithEveryEventAndEveryBegin() {
        let log = CaptureEventLog()
        let start = log.version

        log.record(.mic, .stall)
        let afterOne = log.snapshot()
        XCTAssertNotEqual(afterOne.version, start)
        XCTAssertEqual(log.version, afterOne.version, "nothing new, nothing to copy")

        log.begin()
        XCTAssertNotEqual(log.version, afterOne.version)
        log.seal()
        let sealed = log.version
        log.record(.mic, .giveUp)
        XCTAssertEqual(log.version, sealed, "a sealed log takes nothing, so nothing moves")
    }

    /// With a guard refusing, the device change goes in without its device,
    /// and the read is never made.
    func testADeviceChangeReadsNothingWhileAGuardRefuses() {
        let log = CaptureEventLog()
        log.guardDeviceReads { false }
        var reads = 0

        log.recordDeviceChange(.app) {
            reads += 1
            return "speakers"
        }

        XCTAssertEqual(reads, 0)
        XCTAssertEqual(log.snapshot().events.map(\.detail), [.outputDeviceChange(deviceBefore: nil, deviceAfter: nil)])
    }

    /// Device reads are allowed only while every channel's guard allows
    /// them: the hazard behind the guard (issue #588) is process-wide.
    func testDeviceReadsNeedEveryGuardToAgree() {
        let log = CaptureEventLog()
        let mic = OSAllocatedUnfairLock(initialState: true)
        let app = OSAllocatedUnfairLock(initialState: true)
        XCTAssertTrue(log.mayReadDevices, "no channel, nothing in the way")
        log.guardDeviceReads { mic.withLock { $0 } }
        log.guardDeviceReads { app.withLock { $0 } }
        XCTAssertTrue(log.mayReadDevices)

        app.withLock { $0 = false }
        XCTAssertFalse(log.mayReadDevices, "one channel's attempt in flight blocks the other's read")
        log.begin()
        XCTAssertTrue(log.mayReadDevices, "a new start drops the guards of the handlers it replaces")
    }

    /// The clock is read under the log's lock, so the events' times run in
    /// the order the ring holds them, however many threads record at once.
    func testEventTimesFollowTheRingOrder() {
        let ticks = OSAllocatedUnfairLock(initialState: 0.0)
        let log = CaptureEventLog(capacity: 1000) {
            ticks.withLock { now in
                now += 1
                return now
            }
        }
        DispatchQueue.concurrentPerform(iterations: 800) { index in
            log.record(index.isMultiple(of: 2) ? .mic : .app, .stall)
        }

        let times = log.snapshot().events.map(\.wallSeconds)
        XCTAssertEqual(times.count, 800)
        XCTAssertTrue(zip(times, times.dropFirst()).allSatisfy { $0 < $1 }, "an event recorded later is never timed earlier")
    }

    /// Records from several threads at once all land, none twice.
    func testConcurrentRecordsAllLand() {
        let log = CaptureEventLog(capacity: 1000)
        DispatchQueue.concurrentPerform(iterations: 800) { index in
            log.record(index.isMultiple(of: 2) ? .mic : .app, .silencePadding(seconds: Double(index)))
        }

        let seconds = log.snapshot().events.compactMap { event -> Double? in
            guard case let .silencePadding(seconds) = event.detail else { return nil }
            return seconds
        }
        XCTAssertEqual(Set(seconds).count, 800)
    }
}
