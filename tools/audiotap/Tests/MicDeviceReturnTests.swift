@testable import AudioTapLib
@preconcurrency import AVFoundation
import CoreAudio
import os
import XCTest

/// A configured microphone that drops out and comes back while the system
/// default stays where it is. The handler and the session are the real ones,
/// only the devices are scripted.
@MainActor
final class MicDeviceReturnTests: XCTestCase {
    private typealias Device = ScriptedInputHAL

    private let device = ScriptedInputHAL()
    private let system = ScriptedDefaultInput()
    /// Looks that found the configured microphone not ready.
    private let misses = TestCounter()
    private var url = URL(fileURLWithPath: "/dev/null")

    override func setUp() async throws {
        try await super.setUp()
        url = FileManager.default.temporaryDirectory.appendingPathComponent("mic-return-\(UUID().uuidString).wav")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: url)
        try await super.tearDown()
    }

    private func start(_ uid: String?) throws -> MicCaptureHandler {
        let device = device
        let makeSession: () -> any MicEngineSessionProviding = { device.makeSession() }
        let handler = MicCaptureHandler(
            outputURL: url, sessionFactory: makeSession, inputListenerRegistrar: system.registrar,
        )
        handler.startSeams.resolveDeviceID = device.hal.deviceForUID
        handler.deviceReturn.interval = 0.05
        handler.deviceReturn.isReady = { [misses] uid in
            let ready = MicInputSession.isReady(uid: uid, hal: device.hal)
            if !ready { misses.increment() }
            return ready
        }
        try handler.start(deviceUID: uid)
        return handler
    }

    private func wait(_ timeout: TimeInterval = 5, until done: () -> Bool) -> Bool {
        let deadline = Date(timeIntervalSinceNow: timeout)
        while !done(), Date() < deadline {
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        return done()
    }

    private func isOn(_ id: AudioDeviceID, _ handler: MicCaptureHandler) -> Bool {
        handler.isRecording && handler.session.boundInputDevice?.uid == "uid-\(id)"
    }

    private func restarts(_ handler: MicCaptureHandler) -> [CaptureRestartReason] {
        handler.events.log.snapshot().events.compactMap { event in
            if case let .restart(reason) = event.detail { reason } else { nil }
        }
    }

    /// On the headset, and by its return: the progress watchdog restarts this
    /// capture without buffers after some seconds, and finds it too.
    private func isBack(_ handler: MicCaptureHandler) -> Bool {
        isOn(Device.headset, handler) && restarts(handler).last == .configuredDeviceReturned
    }

    /// The headset was reset in the middle of a recording.
    func testAConfiguredMicrophoneThatComesBackIsTakenAgain() throws {
        let handler = try start("headset")
        defer { handler.stop() }
        device.disconnect(Device.headset)
        system.notifyDeviceList()
        XCTAssertTrue(wait { isOn(Device.builtIn, handler) })

        device.reconnect(Device.headset, as: "headset")
        system.notifyDeviceList()

        XCTAssertTrue(wait { isBack(handler) })
        XCTAssertEqual(restarts(handler).first, .configurationChange)
    }

    /// It was off when the recording started.
    func testAConfiguredMicrophoneThatArrivesAfterTheStartIsTaken() throws {
        device.disconnect(Device.headset)
        let handler = try start("headset")
        defer { handler.stop() }
        XCTAssertTrue(isOn(Device.builtIn, handler))

        device.reconnect(Device.headset, as: "headset")
        system.notifyDeviceList()

        XCTAssertTrue(wait { isBack(handler) })
    }

    /// Back before the default was even open: the notification comes while
    /// that attempt is out and nothing may be restarted.
    func testAReturnDuringTheFallbackIsNotLost() throws {
        let handler = try start("headset")
        defer { handler.stop() }
        let (device, system) = (device, system)
        let once = OSAllocatedUnfairLock(initialState: true)
        device.whileStarting {
            guard once.withLock({ first in
                defer { first = false }
                return first
            }) else { return }
            device.reconnect(Device.headset, as: "headset")
            DispatchQueue.main.sync { MainActor.assumeIsolated { system.notifyDeviceList() } }
        }

        device.disconnect(Device.headset)

        XCTAssertTrue(wait { isBack(handler) })
        XCTAssertTrue(device.calls.contains(.start(Device.builtIn)), "it did go to the default first")
    }

    /// Switched off, its UID still resolves for a while. Every change of the
    /// list meanwhile finds the same dead device.
    func testADeadDeviceThatStillResolvesIsNotTriedAgain() throws {
        let handler = try start("headset")
        defer { handler.stop() }
        device.switchOff(Device.headset)
        device.raise(.configuration, on: Device.headset)
        XCTAssertTrue(wait { isOn(Device.builtIn, handler) })
        let before = restarts(handler)

        for _ in 0 ..< 3 {
            system.notifyDeviceList()
        }
        XCTAssertFalse(wait(0.3) { restarts(handler) != before })
        XCTAssertTrue(isOn(Device.builtIn, handler))
    }

    /// Other devices come and go; the one in use is left alone.
    func testAnUnrelatedChangeOfTheListRestartsNothing() throws {
        let handler = try start("headset")
        defer { handler.stop() }

        system.notifyDeviceList()

        XCTAssertFalse(wait(0.3) { !restarts(handler).isEmpty })
        XCTAssertTrue(isOn(Device.headset, handler))
    }

    /// The lookup failed for a moment and nothing else happened.
    func testAnInputThatStillStandsIsKeptWhenItsDeviceIsFoundAgain() throws {
        let handler = try start("headset")
        defer { handler.stop() }
        let isReady = handler.deviceReturn.isReady
        let looks = TestCounter()
        handler.deviceReturn.isReady = { _ in
            looks.increment()
            return false
        }
        system.notifyDeviceList()
        XCTAssertTrue(wait { looks.total == 1 })
        handler.deviceReturn.isReady = isReady
        system.notifyDeviceList()

        XCTAssertFalse(wait(0.3) { !restarts(handler).isEmpty })
        XCTAssertTrue(isOn(Device.headset, handler))
    }

    /// Listed again, with no rate yet, and nothing says when it has one. The
    /// microphone in use is not given up before that.
    func testAMicrophoneThatIsBackButNotReadyIsWaitedForWithoutAGap() throws {
        let handler = try start("headset")
        defer { handler.stop() }
        device.disconnect(Device.headset)
        XCTAssertTrue(wait { isOn(Device.builtIn, handler) })

        device.set(\.sampleRate, of: Device.headset, to: 0)
        device.reconnect(Device.headset, as: "headset")
        system.notifyDeviceList()
        XCTAssertFalse(wait(0.3) { restarts(handler).count > 1 }, "the default is kept meanwhile")

        device.set(\.sampleRate, of: Device.headset, to: 16000)
        XCTAssertTrue(wait { isBack(handler) })
    }

    /// Alive again before the system took it off the list: the same device,
    /// and no notification at all.
    func testADeviceThatComesAliveAgainWithoutLeavingTheListIsTaken() throws {
        let handler = try start("headset")
        defer { handler.stop() }
        device.switchOff(Device.headset)
        device.raise(.configuration, on: Device.headset)
        XCTAssertTrue(wait { isOn(Device.builtIn, handler) && misses.total > 0 })

        device.reconnect(Device.headset, as: "headset")

        XCTAssertTrue(wait { isBack(handler) })
    }

    /// The same for one that was missing from the start.
    func testAMicrophoneMissingAtTheStartIsLookedForWithoutANotification() throws {
        device.disconnect(Device.headset)
        let handler = try start("headset")
        defer { handler.stop() }
        XCTAssertTrue(wait { misses.total > 0 })

        device.reconnect(Device.headset, as: "headset")

        XCTAssertTrue(wait { isBack(handler) })
    }

    /// Ready, and held by another program: tried once, not every two seconds.
    func testAMicrophoneThatDoesNotOpenIsTriedAgainOnlyAfterItWasGone() throws {
        device.refuseToOpen(Device.headset)
        let handler = try start("headset")
        defer { handler.stop() }
        XCTAssertTrue(isOn(Device.builtIn, handler))
        XCTAssertFalse(wait(0.3) { !restarts(handler).isEmpty })

        device.openAgain(Device.headset)
        device.disconnect(Device.headset)
        system.notifyDeviceList()
        XCTAssertFalse(wait(0.3) { !restarts(handler).isEmpty })
        device.reconnect(Device.headset, as: "headset")

        XCTAssertTrue(wait { isBack(handler) })
    }

    func testAStalledCaptureIsRevivedOnlyByAMicrophoneThatWasGone() {
        var report = MicPinReport()
        XCTAssertFalse(report.shouldReturn(ready: true, stalled: true), "it stalled on the device it still has")
        XCTAssertFalse(report.shouldReturn(ready: false, stalled: true))
        XCTAssertTrue(report.shouldReturn(ready: true, stalled: true))
        XCTAssertFalse(report.shouldReturn(ready: true, stalled: true), "once per return")
    }

    func testThePauseGrowsWithReturnsThatFailed() {
        XCTAssertEqual((0 ... 6).map { MicDeviceReturn.pause(afterFailedReturns: $0) }, [0, 4, 8, 16, 32, 60, 60])
    }

    /// Ready at each look and gone when the input is opened. The list changes
    /// each time, which does not get around the pause.
    func testReturnsThatFailAreSpacedOut() throws {
        let handler = try start("headset")
        defer { handler.stop() }
        handler.deviceReturn.pause = { $0 == 0 ? 0 : 1000 }
        device.switchOff(Device.headset)
        device.raise(.configuration, on: Device.headset)
        XCTAssertTrue(wait { isOn(Device.builtIn, handler) })

        let looks = TestCounter()
        handler.deviceReturn.isReady = { _ in
            looks.increment()
            return true
        }
        XCTAssertTrue(wait {
            system.notifyDeviceList()
            return looks.total > 10
        })
        XCTAssertEqual(restarts(handler).filter { $0 == .configuredDeviceReturned }.count, 1)
    }

    /// Released for lack of audio, and nothing says when the headset is ready:
    /// it is listed before that.
    func testAStalledCaptureGoesOnLookingUntilTheMicrophoneIsReady() throws {
        let harness = MicWatchdogHarness()
        defer { harness.tearDown() }
        let resolve: @Sendable (String) -> AudioDeviceID = { _ in Device.headset }
        let handler = try harness.makeHandler(deviceUID: "headset", resolveDeviceID: resolve)
        defer { handler.stop() }
        let ready = OSAllocatedUnfairLock(initialState: false)
        handler.deviceReturn.isReady = { [misses] _ in
            let ready = ready.withLock { $0 }
            if !ready { misses.increment() }
            return ready
        }
        harness.clock.advance(by: 120) { settle(handler) }
        XCTAssertEqual(harness.stalls.count, 1)
        XCTAssertTrue(wait { misses.total > 0 })
        let sessions = harness.sessions.count

        ready.withLock { $0 = true }
        XCTAssertTrue(wait {
            harness.clock.advance(by: 2)
            return harness.sessions.count > sessions
        })
        settle(handler)
        XCTAssertTrue(restarts(handler).contains(.revival))
    }

    /// With nothing configured there is nothing to go back to.
    func testOnlyAConfiguredMicrophoneIsWaitedFor() throws {
        let following = try start(nil)
        XCTAssertFalse(system.watchesDeviceList)
        following.stop()

        let pinned = try start("headset")
        XCTAssertTrue(system.watchesDeviceList)
        pinned.stop()
        XCTAssertFalse(system.watchesDeviceList, "the stop takes the listener back")
    }
}
