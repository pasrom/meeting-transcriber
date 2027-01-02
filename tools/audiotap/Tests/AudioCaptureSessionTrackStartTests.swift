@testable import AudioTapLib
@preconcurrency import AVFoundation
import XCTest

/// The time of day at which a track begins, through the session that reads the
/// clocks. The microphone is a stand-in and so are the clocks.
@available(macOS 14.2, *)
@MainActor
final class AudioCaptureSessionTrackStartTests: XCTestCase {
    nonisolated private static let started = ClockReading(date: Date(timeIntervalSince1970: 1_777_000_000), ticks: secondsToMachTicks(5000))

    /// Records a buffer that the device stamped 3.5 s after the start and that is
    /// worked on at `handled`, and one right behind it, in a recording of 60 s by the host clock.
    private func record(wallClockSeconds: TimeInterval = 60, stamped: Double = 3.5, handled: Double = 4) throws -> AudioCaptureResult {
        let engine = ScriptedMicSession()
        defer { engine.release() }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("track-start-\(UUID().uuidString)_mic.wav")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let makeHandler: (URL?, CaptureEventLog) -> MicCaptureHandler = { outputURL, log in
            let handler = MicCaptureHandler(outputURL: outputURL, sessionFactory: { engine }, eventLog: log)
            handler.startSeams.hostTicks = { Self.started.ticks + secondsToMachTicks(handled) }
            return handler
        }
        let session = AudioCaptureSession(
            AudioCaptureConfiguration(pids: [], appOutputURL: nil, micOutputURL: url, sampleRate: 48000, channels: 2),
            appAttemptBody: nil, micSessionFactory: nil,
            micHandlerFactory: makeHandler,
        )
        session.readClocks = { Self.started }
        try session.start()
        engine.deliver(hostTime: Self.started.ticks + secondsToMachTicks(stamped))
        engine.deliver(hostTime: Self.started.ticks + secondsToMachTicks(stamped + 0.01))
        session.readClocks = {
            ClockReading(
                date: Self.started.date.addingTimeInterval(wallClockSeconds), ticks: Self.started.ticks + secondsToMachTicks(60),
            )
        }
        return session.stop()
    }

    func testTheResultSaysWhenTheTrackBegins() throws {
        let start = try XCTUnwrap(record().micStartDate)

        XCTAssertEqual(start.timeIntervalSince(Self.started.date), 3.5, accuracy: 0.001)
    }

    /// The first buffer can wait for the stop to be worked on. What counts is when
    /// it was recorded, and a stamp from after the stop is none.
    func testABufferTheStopHandsOverBeginsWhenItWasRecorded() throws {
        let start = try XCTUnwrap(record(stamped: 59.95, handled: 60.1).micStartDate)
        XCTAssertEqual(start.timeIntervalSince(Self.started.date), 59.95, accuracy: 0.001)
        XCTAssertNil(try record(stamped: 60.1, handled: 60.1).micStartDate)
    }

    func testARecordingTheMacSleptInDoesNotSay() throws {
        let result = try record(wallClockSeconds: 90)

        XCTAssertNotNil(result.micAudioFileURL, "the track itself is there")
        XCTAssertNil(result.micStartDate)
    }
}
