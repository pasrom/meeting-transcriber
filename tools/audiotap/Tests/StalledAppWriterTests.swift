@testable import AudioTapLib
@preconcurrency import AVFoundation
import os
import XCTest

/// The app track's file stops taking data for a while. What that costs beyond
/// the ring, in either track. The callbacks, the rings and the files are the
/// real ones, only the devices are scripted.
@available(macOS 14.2, *)
final class StalledAppWriterTests: XCTestCase {
    private let tap = ScriptedTap()
    private let disk = StuckDisk()

    // MARK: - Stop

    /// The stop waits for the app's file and the conversation goes on. Nothing
    /// of that is in a track, and all from before the stop is.
    func testNothingSaidWhileTheStopWaitsIsRecorded() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("stop-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let microphone = ScriptedInputHAL()
        let session = makeSession(in: folder, microphone: microphone)
        try session.start()

        let begin = mach_absolute_time()
        for cycle in 0 ..< 50 {
            deliver(0.25, to: microphone, stamped: begin + secondsToMachTicks(Double(cycle) * ScriptedTap.cycleSeconds))
        }
        XCTAssertTrue(disk.waitForAWrite())

        let deliveredLate = OSAllocatedUnfairLock(initialState: 0)
        let conversation = Thread { [self] in
            // Once the stop has begun: until then it is part of the recording.
            while !tap.gateIsShut(ofTap: 0) {
                usleep(1000)
            }
            usleep(20000)
            // By the clock: the stop waits 2 s at most, however slow the machine is.
            let end = Date(timeIntervalSinceNow: 0.5)
            repeat {
                deliver(0.75, to: microphone, stamped: mach_absolute_time())
                deliveredLate.withLock { $0 += 1 }
                usleep(10000)
            } while Date() < end
            disk.release()
        }
        conversation.start()
        let result = session.stop()

        XCTAssertGreaterThan(deliveredLate.withLock { $0 }, 0, "precondition: the stop waited meanwhile")
        let spoken = 50 * ScriptedTap.cycleSeconds
        let microphoneTrack = try readWrittenMono(XCTUnwrap(result.micAudioFileURL))
        XCTAssertEqual(Double(microphoneTrack.count) / speechSampleRate, spoken, accuracy: 0.02)
        XCTAssertLessThan(microphoneTrack.max() ?? 1, 0.5)
        let appTrack = try Data(contentsOf: folder.appendingPathComponent("app.tmp"))
        let appSeconds = Double(appTrack.count / MemoryLayout<Float>.size) / speechSampleRate
        XCTAssertEqual(appSeconds, spoken, accuracy: 0.02)
        let appPeak = appTrack.withUnsafeBytes { $0.bindMemory(to: Float.self).max() }
        XCTAssertLessThan(appPeak ?? 1, 0.5)
        // Its device is told to stop first, which can take as long as it likes.
        XCTAssertEqual(tap.devicesStoppedWithAnOpenGate, 0)
    }

    private func makeSession(in folder: URL, microphone: ScriptedInputHAL) -> AudioCaptureSession {
        let (tap, disk) = (tap, disk)
        let makeInput: () -> any MicEngineSessionProviding = { microphone.makeSession() }
        let makeApp: (Int32?, CaptureEventLog) -> AppAudioCapture = { fd, _ in
            let capture = tap.makeCapture(writingTo: fd)
            capture.trackWriter.writeBytes = disk.write
            return capture
        }
        return AudioCaptureSession(
            AudioCaptureConfiguration(
                pids: [1], appOutputURL: folder.appendingPathComponent("app.tmp"),
                micOutputURL: folder.appendingPathComponent("mic.wav"), sampleRate: 48000, channels: 2,
            ),
            appAttemptBody: nil, micSessionFactory: makeInput, appCaptureFactory: makeApp,
        )
    }

    private func deliver(_ level: Float, to microphone: ScriptedInputHAL, stamped ticks: UInt64) {
        tap.deliver(level, stamped: ticks)
        microphone.callBack(frames: ScriptedTap.framesPerCycle, levels: [level], hostTime: ticks)
    }

    // MARK: - Rate

    /// The device goes from 48 to 96 kHz while the file hangs for longer than the
    /// ring holds. A rise that is found late makes the track longer for good, so it
    /// has to be found where it is, not where the loss was noticed.
    func testARateThatRoseBehindAFullRingIsFollowedFromWhereItRose() throws {
        let track = ScriptedTrack(for: self)
        let capture = tap.makeCapture(writingTo: track.fd)
        capture.trackWriter.writeBytes = disk.write
        try capture.start()

        let (atTheOldRate, waiting, afterwards) = (1, 563, 100)
        let cycles = atTheOldRate + waiting + afterwards
        // Up to now, as for real: no stamp lies ahead of the clock.
        let begin = mach_absolute_time() - secondsToMachTicks(Double(cycles) * ScriptedTap.cycleSeconds)
        func deliver(_ level: Float, cycle: Int, frames: Int) {
            tap.deliver(level, stamped: begin + secondsToMachTicks(Double(cycle) * ScriptedTap.cycleSeconds), frames: frames)
        }
        let doubled = 2 * ScriptedTap.framesPerCycle
        deliver(0.25, cycle: 0, frames: ScriptedTap.framesPerCycle)
        XCTAssertTrue(disk.waitForAWrite())
        for cycle in atTheOldRate ..< atTheOldRate + waiting {
            deliver(0.25, cycle: cycle, frames: doubled)
        }
        disk.release()
        wait(until: "the ring is empty") { !track.samples.isEmpty && capture.actualSampleRate == 2 * ScriptedTap.rate }
        settle(0.3)
        for cycle in cycles - afterwards ..< cycles {
            deliver(0.75, cycle: cycle, frames: doubled)
        }
        capture.stop()

        XCTAssertGreaterThan(capture.ioTiming.total.droppedSeconds, 0, "precondition")
        let found = try XCTUnwrap(track.samples.firstIndex { $0 > 0.7 })
        let belongs = Double(cycles - afterwards) * ScriptedTap.cycleSeconds
        // What two windows at the old rate cost, as without a loss.
        XCTAssertEqual(Double(found) / speechSampleRate, belongs, accuracy: 3 * DeliveredRateTracker.windowSeconds)
    }

    // MARK: - Beginning of the track

    /// An empty buffer says that the device runs. The track begins with the first
    /// one that has audio, and so does the time the microphone is placed by.
    func testTheTrackBeginsWithTheFirstBufferThatHasAudio() throws {
        let track = ScriptedTrack(for: self)
        let capture = tap.makeCapture(writingTo: track.fd)
        try capture.start()
        tap.deliver(0, stamped: mach_absolute_time(), frames: 0)
        wait(until: "the empty buffer is handled") { capture.tapSession?.hasDelivered == true }
        settle(0.05)
        XCTAssertEqual(capture.appFirstFrameTime, 0, "nothing is in the track yet")

        let first = mach_absolute_time()
        for cycle in 0 ..< 20 {
            tap.deliver(0.5, stamped: first + secondsToMachTicks(Double(cycle) * ScriptedTap.cycleSeconds))
        }
        capture.stop()

        XCTAssertGreaterThanOrEqual(capture.appFirstFrameTime, first)
        XCTAssertGreaterThan(track.samples.first ?? 0, 0.1, "without silence for the empty one")
    }

    // MARK: - Helpers

    private func wait(until what: String, line: UInt = #line, _ condition: () -> Bool) {
        let deadline = Date(timeIntervalSinceNow: 10)
        while !condition(), Date() < deadline {
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.005))
        }
        XCTAssertTrue(condition(), "never came: \(what)", line: line)
    }
}
