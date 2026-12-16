@testable import AudioTapLib
@preconcurrency import AVFoundation
import os
import XCTest

/// The session's event log is the one both channels record into, through the
/// production factories rather than the handler seam (issue #1108).
@available(macOS 14.2, *)
@MainActor
final class AudioCaptureSessionEventLogTests: XCTestCase {
    private func makeSession(app: Bool) -> AudioCaptureSession {
        let stem = UUID().uuidString
        let dir = FileManager.default.temporaryDirectory
        let micURL = dir.appendingPathComponent("event-log-\(stem)_mic.wav")
        let appURL = dir.appendingPathComponent("event-log-\(stem)_app16k_raw.tmp")
        addTeardownBlock {
            try? FileManager.default.removeItem(at: micURL)
            try? FileManager.default.removeItem(at: appURL)
        }
        let engine = ScriptedMicSession()
        return AudioCaptureSession(
            AudioCaptureConfiguration(
                pids: [1], appOutputURL: app ? appURL : nil, micOutputURL: micURL, sampleRate: 48000, channels: 2,
            ),
            appAttemptBody: { nil },
            micSessionFactory: { engine },
        )
    }

    func testTheMicrophoneRecordsIntoTheSessionsLog() throws {
        let session = makeSession(app: false)

        try session.start()
        _ = session.stop()

        let events = session.captureEvents.events
        XCTAssertEqual(events.map(\.detail), [.engineStart(sampleRate: 48000)])
        XCTAssertEqual(events.map(\.channel), [.mic])
    }

    /// A stopped session's log no longer changes: a mute after the stop has
    /// no microphone left to mute.
    func testTheLogIsReadableAfterTheStop() throws {
        let session = makeSession(app: false)
        try session.start()
        session.setMicMuted(true)
        _ = session.stop()

        session.setMicMuted(false)

        XCTAssertEqual(session.captureEvents.events.map(\.detail), [
            .engineStart(sampleRate: 48000), .muteToggled(muted: true),
        ])
    }

    /// A stop that lands while a stall bridge is being written: the silence
    /// that reached the track is in the log, with its written length, not
    /// lost to the seal.
    func testAStopDuringAStallBridgeKeepsItsPaddingEvent() throws {
        let (padding, trackSeconds) = try stopDuringABridge(stopWait: 2, releaseAfter: 0.3)

        XCTAssertEqual(padding.count, 1)
        XCTAssertEqual(try XCTUnwrap(padding.first), trackSeconds - 0.01, accuracy: 0.002, "all the track but its one buffer")
    }

    /// A stop that gives up waiting for the chunk in flight still records
    /// what the bridge wrote before it; the abandoned chunk is never written.
    func testAStopThatAbandonsTheBridgeChunkKeepsThePaddingWrittenBefore() throws {
        let (padding, trackSeconds) = try stopDuringABridge(stopWait: 0.1, releaseAfter: 0.5)

        XCTAssertEqual(padding.count, 1)
        XCTAssertEqual(try XCTUnwrap(padding.first), 2, accuracy: 0.002, "the two chunks before the parked one")
        XCTAssertEqual(trackSeconds - 0.01, 2, accuracy: 0.002, "and only those reached the track")
    }

    /// Parks a stall bridge at its third chunk, stops the session, releases
    /// the chunk after `releaseAfter` seconds, and returns the padding events
    /// and the track's final length.
    private func stopDuringABridge(
        stopWait: TimeInterval, releaseAfter: TimeInterval,
    ) throws -> (padding: [Double], trackSeconds: Double) {
        let harness = MicWatchdogHarness()
        defer { harness.tearDown() }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("bridge-\(UUID().uuidString)_mic.wav")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let parked = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let chunks = OSAllocatedUnfairLock(initialState: 0)
        let factory = harness.factory
        let clock = harness.clock
        let makeEngine: () -> any MicEngineSessionProviding = { factory.make() }
        var built: MicCaptureHandler?
        let makeHandler: (URL, CaptureEventLog) -> MicCaptureHandler = { outputURL, eventLog in
            let handler = MicCaptureHandler(
                outputURL: outputURL, sessionFactory: makeEngine,
                scheduleOnMain: clock.scheduler, clock: clock.reading, eventLog: eventLog,
            )
            handler.bridgeGate.stopWait = stopWait
            handler.bridgeGate.beforeChunk = {
                guard chunks.withLock({ count in
                    count += 1
                    return count
                }) == 3 else { return }
                parked.signal()
                release.wait()
            }
            built = handler
            return handler
        }
        let session = AudioCaptureSession(
            AudioCaptureConfiguration(pids: [], appOutputURL: nil, micOutputURL: url, sampleRate: 48000, channels: 2),
            appAttemptBody: nil, micSessionFactory: nil, micHandlerFactory: makeHandler,
        )
        try session.start()
        let mic = try XCTUnwrap(built)
        try XCTUnwrap(factory.sessions.first).deliver(hostTime: harness.hostTime(secondsAgo: 60))
        clock.advance(by: 120) { settle(mic) }

        mic.handleDeviceChange()
        XCTAssertEqual(parked.wait(timeout: .now() + 5), .success, "the bridge reached its third chunk")
        DispatchQueue.global().asyncAfter(deadline: .now() + releaseAfter) { release.signal() }
        _ = session.stop()
        mic.restartQueue.sync {}

        let padding = session.captureEvents.events.compactMap { event -> Double? in
            guard case let .silencePadding(seconds) = event.detail else { return nil }
            return seconds
        }
        return (padding, try Double(AVAudioFile(forReading: url).length) / speechSampleRate)
    }

    /// A call that lands after the stop, a stall bridge finishing its write
    /// say, records nothing: the session sealed its log, which `/state` reads
    /// as final.
    func testPaddingAfterTheStopIsNotRecorded() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("late-\(UUID().uuidString)_mic.wav")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let engine = ScriptedMicSession()
        let makeEngine: () -> any MicEngineSessionProviding = { engine }
        var built: MicCaptureHandler?
        let makeHandler: (URL, CaptureEventLog) -> MicCaptureHandler = { outputURL, eventLog in
            let handler = MicCaptureHandler(outputURL: outputURL, sessionFactory: makeEngine, eventLog: eventLog)
            built = handler
            return handler
        }
        let session = AudioCaptureSession(
            AudioCaptureConfiguration(pids: [], appOutputURL: nil, micOutputURL: url, sampleRate: 48000, channels: 2),
            appAttemptBody: nil, micSessionFactory: nil, micHandlerFactory: makeHandler,
        )
        try session.start()
        _ = session.stop()

        try XCTUnwrap(built).recordPadding(frames: 16000, atTrackSeconds: 1)

        XCTAssertEqual(session.captureEvents.events.map(\.detail), [.engineStart(sampleRate: 48000)])
    }
}
