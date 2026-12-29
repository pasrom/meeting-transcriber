@testable import AudioTapLib
@preconcurrency import AVFoundation
import CoreAudio
import os
import XCTest

/// Who writes the track, and when: one writer at a time across restarts, all
/// that was captured by the time a stop returns, and nothing that was
/// captured while muted, however late it is written.
@MainActor
final class MicRecordingWriterTests: XCTestCase {
    private typealias Device = ScriptedInputHAL

    private var recording = MicRecordingFixture()

    override func setUp() async throws {
        try await super.setUp()
        recording = MicRecordingFixture()
    }

    override func tearDown() async throws {
        recording.tearDown()
        try await super.tearDown()
    }

    /// Start, and hold the writer inside its first block.
    private func startWithTheWriterHeld(deviceUID: String? = nil, rate: Double = 48000) throws {
        try recording.handler.start(deviceUID: deviceUID)
        recording.sink.hold()
        recording.capture(10, level: 0.25, rate: rate)
        XCTAssertEqual(recording.sink.entered.wait(timeout: .now() + 5), .success)
    }

    // MARK: - Mute

    /// Private words, spoken while muted and still waiting for the writer when
    /// the mute was lifted.
    func testWhatWasSaidWhileMutedStaysOutHoweverLateItIsWritten() throws {
        try startWithTheWriterHeld()
        recording.handler.setMuted(true)
        recording.capture(22, level: 0.9)
        recording.handler.setMuted(false)
        recording.capture(60, level: 0.25)
        recording.sink.release()
        recording.handler.stop()

        let track = try recording.track()
        XCTAssertLessThan(track.max() ?? 1, 0.4, "muted speech is in the file")
        XCTAssertLessThan(recording.sink.samples.max() ?? 1, 0.4, "muted speech reached the live captions")
        XCTAssertEqual(track.last { $0 != 0 } ?? 0, 0.25, accuracy: 0.05, "the rest is audible")
        let muted = try XCTUnwrap(recording.handler.muteIntervals.first)
        XCTAssertEqual(muted.end - muted.start, 0.22 + MicMuteSchedule.unmuteMargin, accuracy: 0.01)
    }

    /// The live captions drop what was said during a pause by this time, however
    /// late the writer hands it on.
    func testLiveBuffersSayWhenTheyWereCaptured() throws {
        let start = recording.clock.ticks
        try startWithTheWriterHeld()
        recording.capture(30, level: 0.25)
        recording.clock.advance(5)
        recording.sink.release()
        recording.handler.stop()

        let seconds = recording.sink.capturedSince.map { machTicksToSeconds($0) - machTicksToSeconds(start) }
        XCTAssertEqual(seconds.count, 4)
        for (block, second) in seconds.enumerated() {
            XCTAssertEqual(second, Double(block) * MicInputAssembler.blockSeconds, accuracy: 0.001)
        }
    }

    /// The captions have a buffer in hand when the stop gives up. Let go of after
    /// the stop, it could end up with the next recording.
    func testTheStopDoesNotReturnInTheMiddleOfACaption() throws {
        recording.handler.bridgeGate.stopWait = 0.05
        try startWithTheWriterHeld()
        let (sink, released) = (recording.sink, TestFlag())
        // After the second the session is given at most.
        DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) {
            released.set()
            sink.release()
        }

        recording.handler.stop()

        XCTAssertTrue(released.isSet)
    }

    // MARK: - One writer

    /// The old input's block hangs in its write for longer than a teardown
    /// waits, and the new input has audio to write: same file, same anchor,
    /// same level.
    func testARestartNeverPutsASecondWriterOnTheTrack() throws {
        try startWithTheWriterHeld()
        recording.handler.handleDeviceChange()
        let starts = { self.recording.device.calls.filter { $0 == .start(Device.builtIn) }.count }
        if recording.wait(1, until: { starts() == 2 && self.recording.handler.isRecording }) {
            recording.capture(20, level: 0.25, gate: 1)
            Thread.sleep(forTimeInterval: 0.3)
        }
        XCTAssertEqual(recording.sink.mostInside, 1)

        recording.sink.release()
        XCTAssertTrue(recording.wait { starts() == 2 && self.recording.handler.isRecording }, "the track is not given up")
        recording.capture(20, level: 0.5, gate: 1)
        recording.handler.stop()
        XCTAssertEqual(recording.sink.mostInside, 1)
        XCTAssertEqual(try recording.track().max() ?? 0, 0.5, accuracy: 0.1, "the new input is in the file")
    }

    /// The volume never answers again: no input is opened for it, and the user
    /// is told instead of the restart waiting for good.
    func testAWriteThatNeverEndsEndsTheTrackAndSaysSo() throws {
        recording.handler.bridgeGate.restartWait = 0.05
        let gaveUp = TestCounter()
        recording.handler.onGiveUp = { gaveUp.increment() }
        try startWithTheWriterHeld()
        recording.handler.handleDeviceChange()
        XCTAssertTrue(recording.wait { gaveUp.total == 1 })
        XCTAssertEqual(recording.latestGate, 0)
    }

    /// The capture had stalled already, so it goes back to that: told as a
    /// stall, and the track is kept for when the volume and an input come back.
    func testAWriteThatHangsThroughARevivalStallsAndKeepsTheTrack() throws {
        recording.handler.bridgeGate.restartWait = 0.05
        let stalls = TestCounter()
        let gaveUp = TestCounter()
        recording.handler.onStall = { _ in stalls.increment() }
        recording.handler.onGiveUp = { gaveUp.increment() }
        try startWithTheWriterHeld()
        recording.handler.stallSilentCapture()
        recording.handler.handleDeviceChange()
        recording.handler.progress.lastKnownDeliveryAt -= MicCaptureProgressPolicy.maxSecondsWithoutAudio
        XCTAssertTrue(recording.wait { stalls.total == 2 })
        XCTAssertEqual(gaveUp.total, 0)

        recording.sink.release()
        recording.handler.handleDeviceChange()
        XCTAssertTrue(recording.wait { self.recording.handler.isRecording })
        recording.capture(20, level: 0.5, gate: recording.latestGate)
        recording.handler.stop()
        XCTAssertEqual(try recording.track().max() ?? 0, 0.5, accuracy: 0.1, "the new input is in the file")
    }

    /// A stall because of the write, ended by a change of the input. The first
    /// attempts still find the write hanging; the one that gets through has
    /// the whole wait to bridge, longer than a gap may be otherwise.
    func testARevivalThatFoundTheWriteHangingStillBridgesTheStall() throws {
        recording.handler.bridgeGate.restartWait = 0.05
        try startWithTheWriterHeld()
        recording.handler.stallSilentCapture()
        let stalled = TimelineAnchor.maxGapSeconds + 10
        recording.clock.advance(stalled)
        recording.handler.handleDeviceChange()
        XCTAssertTrue(recording.wait { self.recording.handler.restartRetryCount > 0 })
        recording.sink.release()
        XCTAssertTrue(recording.wait { self.recording.handler.isRecording })
        recording.capture(20, level: 0.25, gate: recording.latestGate)
        recording.handler.stop()
        XCTAssertEqual(try Double(recording.track().count) / 16000, stalled, accuracy: 1)
    }

    // MARK: - Stop

    /// Nine callbacks do not fill a block of 100 ms.
    func testAStopWritesWhatHadNotFilledABlock() throws {
        try recording.handler.start()
        recording.capture(9, level: 0.25)
        recording.handler.stop()
        XCTAssertEqual(try Double(recording.track().count), 1440, accuracy: 100, "but for what the resampler holds back")
    }

    func testAStopWritesWhatIsWaitingInTheRing() throws {
        try startWithTheWriterHeld()
        recording.capture(100, level: 0.25)
        let sink = recording.sink
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { sink.release() }
        recording.handler.stop()
        XCTAssertGreaterThan(try recording.track().count, 17400)
    }

    /// The other half: a volume that does not answer costs neither a frozen app
    /// nor the tail. The write that is out and what waited behind it reach the
    /// file when it does, and the file is complete then, its header included. The
    /// live captions can belong to the next recording by that time.
    func testAStopGivesUpOnAStuckWriteAndTheRestIsWrittenLater() async throws {
        let disk = try startOnAStuckDisk()
        defer { disk.release() }
        recording.capture(110, level: 0.25)
        XCTAssertTrue(disk.waitForAWrite())

        let unfinished = try XCTUnwrap(stopWithoutTheDisk())
        XCTAssertTrue(UnfinishedTrack.includes(recording.url))
        disk.release()
        await unfinished.finished()

        XCTAssertFalse(UnfinishedTrack.includes(recording.url))
        XCTAssertEqual(try Double(recording.track().count), 17600, accuracy: 200, "but for the resampler's edges")
        XCTAssertEqual(recording.sink.samples.count, 0)
    }

    /// The second one finds blocks that still wait for the write that is out. It
    /// must not close the file in front of them.
    func testASecondStopWaitsForWhatTheFirstOneLeft() async throws {
        let disk = try startOnAStuckDisk()
        defer { disk.release() }
        recording.capture(110, level: 0.25)
        XCTAssertTrue(disk.waitForAWrite())

        let unfinished = try XCTUnwrap(stopWithoutTheDisk())
        XCTAssertIdentical(stopWithoutTheDisk(), unfinished)
        disk.release()
        await unfinished.finished()

        XCTAssertNil(stopWithoutTheDisk())
        XCTAssertEqual(try Double(recording.track().count), 17600, accuracy: 200)
    }

    /// The input was given up over a write that hangs, long before the stop. What
    /// that write has is in no file yet, and its header counts nothing.
    func testAWriteThatOutlivedTheMicrophoneIsStillWaitedFor() throws {
        recording.handler.bridgeGate.restartWait = 0.05
        recording.handler.bridgeGate.stopWait = 0.05
        let gaveUp = TestCounter()
        recording.handler.onGiveUp = { gaveUp.increment() }
        let disk = try startOnAStuckDisk()
        defer { disk.release() }
        recording.capture(11, level: 0.25)
        XCTAssertTrue(disk.waitForAWrite())
        recording.handler.handleDeviceChange()
        XCTAssertTrue(recording.wait { gaveUp.total == 1 })

        XCTAssertNotNil(recording.handler.stop())
        XCTAssertTrue(UnfinishedTrack.includes(recording.url))
        disk.release()
        XCTAssertTrue(recording.wait { !UnfinishedTrack.includes(self.recording.url) })

        XCTAssertEqual(try Double(recording.track().count), 1600, accuracy: 300, "the block that was being written")
    }

    /// Everything is written, and then closing the file hangs, which writes its header.
    func testAStopDoesNotWaitForAFileThatDoesNotClose() async throws {
        let disk = try startOnAStuckDisk(onlyAtItsEnd: true)
        defer { disk.release() }
        recording.capture(110, level: 0.25)

        let unfinished = try XCTUnwrap(stopWithoutTheDisk())
        XCTAssertTrue(UnfinishedTrack.includes(recording.url))
        disk.release()
        await unfinished.finished()

        XCTAssertEqual(try Double(recording.track().count), 17600, accuracy: 200)
    }

    /// The same for a track no recording has, which nobody is told to wait for.
    func testLettingGoOfATrackDoesNotWaitForItsFileToClose() throws {
        let disk = try startOnAStuckDisk(onlyAtItsEnd: true)
        defer { disk.release() }
        recording.capture(110, level: 0.25)

        XCTAssertNil(stopWithoutTheDisk(writesLate: false))

        XCTAssertFalse(UnfinishedTrack.includes(recording.url))
        XCTAssertTrue(disk.waitForAWrite(), "precondition: the close hangs")
    }

    /// The stop, which has to return while the disk is stuck. On a thread of its
    /// own, or one that waits for the disk would take the test with it.
    private func stopWithoutTheDisk(writesLate: Bool = true, line: UInt = #line) -> UnfinishedTrack? {
        recording.handler.bridgeGate.stopWait = 0.05
        let track = OSAllocatedUnfairLock<UnfinishedTrack?>(initialState: nil)
        let returned = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { [handler = recording.handler] in
            let unfinished = handler.stop(writesLate: writesLate)
            track.withLock { $0 = unfinished }
            returned.signal()
        }
        XCTAssertEqual(returned.wait(timeout: .now() + 5), .success, "the stop waits for the disk", line: line)
        return track.withLock { $0 }
    }

    /// Nothing here holds on to the file: the handler alone decides when it closes.
    private func startOnAStuckDisk(onlyAtItsEnd: Bool = false) throws -> StuckDisk {
        try recording.handler.start(deviceUID: nil)
        let settings = try XCTUnwrap(recording.handler.outputFile).fileFormat.settings
        let file = try StuckAudioFile(forWriting: recording.url, settings: settings)
        file.isStuckOnlyAtItsEnd = onlyAtItsEnd
        recording.handler.outputFile = file
        return file.disk
    }

    // MARK: - The configured microphone does not open

    func testAMicrophoneThatDoesNotOpenIsReplacedByTheDefault() throws {
        recording.device.refuseToOpen(Device.headset)
        try recording.handler.start(deviceUID: "headset")
        recording.capture(20, level: 0.25, gate: 1)
        recording.handler.stop()
        XCTAssertEqual(try recording.track().max() ?? 0, 0.25, accuracy: 0.05)
        let events = recording.handler.eventLog.snapshot().events.map(\.detail)
        XCTAssertTrue(events.contains(.pinnedDeviceUnavailable(.refused)), "\(events)")
    }

    /// Another process took the microphone for itself after the start. The
    /// configured one gets every retry it had before; then the default, for
    /// the track would end otherwise.
    func testAMicrophoneThatDoesNotReopenIsReplacedByTheDefault() throws {
        try reopenTheHeadsetWhileItRefuses()
        XCTAssertTrue(recording.wait { self.recording.handler.session.boundInputDevice?.uid == "uid-\(Device.builtIn)" })
        recording.capture(20, level: 0.25, gate: recording.latestGate)
        recording.handler.stop()

        XCTAssertEqual(try recording.track().max() ?? 0, 0.25, accuracy: 0.05)
        XCTAssertEqual(starts(of: Device.headset), 2 + CaptureRestartRetryPolicy.maxAttempts)
        let events = recording.handler.eventLog.snapshot().events.map(\.detail)
        XCTAssertTrue(events.contains(.pinnedDeviceUnavailable(.refused)), "\(events)")
        XCTAssertFalse(events.contains(.giveUp))
    }

    func testTheDefaultIsTheLastTry() throws {
        recording.device.refuseToOpen(Device.builtIn)
        let gaveUp = TestCounter()
        recording.handler.onGiveUp = { gaveUp.increment() }
        try reopenTheHeadsetWhileItRefuses()
        XCTAssertTrue(recording.wait { gaveUp.total > 0 })
        _ = recording.wait(0.2) { false }
        XCTAssertEqual(gaveUp.total, 1)
        XCTAssertEqual(starts(of: Device.builtIn), 1)
    }

    func testADefaultThatDoesNotOpenIsAnError() {
        recording.device.refuseToOpen(Device.builtIn)
        XCTAssertThrowsError(try recording.handler.start())
        XCTAssertEqual(recording.device.calls.filter { $0 == .start(Device.builtIn) }.count, 1)
    }

    private func reopenTheHeadsetWhileItRefuses() throws {
        try recording.handler.start(deviceUID: "headset")
        recording.device.refuseToOpen(Device.headset)
        recording.device.set(\.sampleRate, of: Device.headset, to: 24000)
        recording.device.raise(.configuration, on: Device.headset)
    }

    private func starts(of device: AudioDeviceID) -> Int {
        recording.device.calls.filter { $0 == .start(device) }.count
    }

    // MARK: - No default input

    /// The first start has no retry, so it has to wait itself, and not on the
    /// main thread.
    func testAFirstStartInAMomentWithoutADefaultRecords() throws {
        let (device, waitsOnMain) = (recording.device, TestCounter())
        device.setDefaultInput(nil)
        device.whileWaiting {
            if Thread.isMainThread { waitsOnMain.increment() }
            device.setDefaultInput(Device.builtIn)
        }
        try recording.handler.start()
        recording.capture(20, level: 0.25)
        recording.handler.stop()
        XCTAssertEqual(try recording.track().max() ?? 0, 0.25, accuracy: 0.05)
        XCTAssertEqual(waitsOnMain.total, 0)
    }

    func testAFirstStartWithoutAnyMicrophoneSaysSo() {
        recording.device.setDefaultInput(nil)
        XCTAssertThrowsError(try recording.handler.start()) { error in
            guard case MicCaptureError.noInputDevice = error else { return XCTFail("\(error)") }
        }
    }

    // MARK: - The system default moves

    /// The headset that was the default is switched off. The input notices by
    /// itself and follows; the system's word about it comes later and must not
    /// cut a second gap.
    func testADefaultThatIsInUseAlreadyIsNotReopened() throws {
        recording.device.setDefaultInput(Device.headset)
        try recording.handler.start()
        recording.device.setDefaultInput(Device.builtIn)
        recording.device.disconnect(Device.headset)
        XCTAssertTrue(recording.wait { self.recording.handler.isRecording && self.starts(of: Device.builtIn) == 1 })

        recording.defaultInput.notify()
        XCTAssertTrue(recording.handler.isRecording, "no restart was launched")
        XCTAssertEqual(starts(of: Device.builtIn), 1)
        recording.device.reconnect(Device.headset, as: "headset")
        recording.switchDefaultInput(to: Device.headset)
        XCTAssertTrue(recording.wait { self.starts(of: Device.headset) == 2 }, "another one is followed")
    }

    /// Earbuds into their case and out again during a call: the default input
    /// moves away, the restart onto it fails, and while its retry is starting
    /// the default moves back. A crash inside `AVAudioEngine` was reported in
    /// this order (#1089).
    func testTheDefaultMovesAgainWhileARetryIsStarting() throws {
        let (device, defaultInput) = (recording.device, recording.defaultInput)
        device.setDefaultInput(Device.headset)
        try recording.handler.start()
        recording.capture(20, level: 0.25, rate: 16000)
        let gaveUp = TestCounter()
        recording.handler.onGiveUp = { gaveUp.increment() }

        device.refuseToOpen(Device.builtIn)
        device.whileStarting {
            let calls = device.calls
            guard calls.last == .start(Device.builtIn) else { return }
            let attempts = calls.count { $0 == .start(Device.builtIn) }
            if attempts == 1 {
                device.openAgain(Device.builtIn)
            } else {
                device.setDefaultInput(Device.headset)
                DispatchQueue.main.sync { MainActor.assumeIsolated { defaultInput.notify() } }
            }
        }
        recording.switchDefaultInput(to: Device.builtIn)

        XCTAssertTrue(recording.wait { self.starts(of: Device.headset) == 2 && self.recording.handler.isRecording })
        device.drainEvents()
        XCTAssertEqual(starts(of: Device.builtIn), 2, "the failed attempt and its retry")
        XCTAssertEqual(starts(of: Device.headset), 2, "one restart per change, and no more")
        let events = recording.handler.eventLog.snapshot().events.map(\.detail)
        XCTAssertTrue(events.contains(.restart(.configurationChange)), "the second change was noticed: \(events)")
        XCTAssertFalse(events.contains(.restart(.progressDeadlineRebuild)), "and not by the watchdog")
        XCTAssertTrue(recording.handler.isRecording)
        XCTAssertEqual(gaveUp.total, 0)
        // Every input but the one in use was given back.
        let opened = recording.latestGate + 1
        let closed = { device.calls.filter { if case .destroyIOProc = $0 { true } else { false } }.count }
        XCTAssertTrue(recording.wait { closed() == opened - 1 })
        XCTAssertEqual(opened, 4)

        for dropped in 0 ..< opened - 1 {
            recording.capture(20, level: 0.9, gate: dropped)
        }
        recording.capture(20, level: 0.5, rate: 16000, gate: recording.latestGate)
        recording.handler.stop()
        XCTAssertEqual(recording.sink.mostInside, 1)
        XCTAssertEqual(try recording.track().max() ?? 0, 0.5, accuracy: 0.1, "only the input in use is in the file")
        XCTAssertTrue(recording.wait { closed() == opened })
    }

    /// The configured headset comes back and is often the new default: it is
    /// taken again even if the default did not move.
    func testAConfiguredMicrophoneThatIsBackIsTakenAgain() throws {
        recording.device.disconnect(Device.headset)
        try recording.handler.start(deviceUID: "headset")
        XCTAssertEqual(starts(of: Device.builtIn), 1)
        recording.device.reconnect(Device.headset, as: "headset")
        recording.defaultInput.notify()
        XCTAssertFalse(recording.handler.isRecording, "a restart, not the watchdog 3 s later")
        XCTAssertTrue(recording.wait { self.starts(of: Device.headset) == 1 })
    }
}
