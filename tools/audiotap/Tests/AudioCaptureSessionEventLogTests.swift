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
        let makeHandler: (URL?, CaptureEventLog) -> MicCaptureHandler = { outputURL, eventLog in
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
        return try (padding, Double(AVAudioFile(forReading: url).length) / speechSampleRate)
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
        let makeHandler: (URL?, CaptureEventLog) -> MicCaptureHandler = { outputURL, eventLog in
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

    /// A session with a microphone built through the handler seam and an app
    /// capture built by `app`, both handed the session's log.
    private struct TwoChannels {
        let session: AudioCaptureSession
        let mic: () -> MicCaptureHandler?
        let app: () -> AppAudioCapture?
    }

    private typealias AppCaptureMaker = (AudioCaptureConfiguration, @escaping () throws -> AppTapSession?)
        -> (Int32?, CaptureEventLog) -> AppAudioCapture

    private func makeTwoChannels(
        engine: ScriptedMicSession = ScriptedMicSession(),
        registrar: DefaultInputListenerRegistrar = .system,
        awaitFirstStart: @escaping @Sendable (DispatchGroup, TimeInterval) -> Bool
            = { done, timeout in done.wait(timeout: .now() + timeout) == .success },
        appAttemptBody: @escaping () throws -> AppTapSession? = { nil },
        app: AppCaptureMaker? = nil,
    ) -> TwoChannels {
        let stem = UUID().uuidString
        let dir = FileManager.default.temporaryDirectory
        let micURL = dir.appendingPathComponent("two-\(stem)_mic.wav")
        let appURL = dir.appendingPathComponent("two-\(stem)_app16k_raw.tmp")
        addTeardownBlock {
            try? FileManager.default.removeItem(at: micURL)
            try? FileManager.default.removeItem(at: appURL)
        }
        let config = AudioCaptureConfiguration(
            pids: [1], appOutputURL: appURL, micOutputURL: micURL, sampleRate: 48000, channels: 2,
        )
        let makeEngine: () -> any MicEngineSessionProviding = { engine }
        var mic: MicCaptureHandler?
        let makeHandler: (URL?, CaptureEventLog) -> MicCaptureHandler = { url, eventLog in
            let handler = MicCaptureHandler(
                outputURL: url, sessionFactory: makeEngine, awaitFirstStart: awaitFirstStart,
                inputListenerRegistrar: registrar, eventLog: eventLog,
            )
            mic = handler
            return handler
        }
        // The production closure unless the test builds its own, wrapped to
        // keep what it built.
        let production: AppCaptureMaker = { config, body in AudioCaptureSession.productionAppCapture(config, attemptBody: body) }
        let inner = (app ?? production)(config, appAttemptBody)
        var built: AppAudioCapture?
        let makeCapture: (Int32?, CaptureEventLog) -> AppAudioCapture = { fd, eventLog in
            let capture = inner(fd, eventLog)
            built = capture
            return capture
        }
        let session = AudioCaptureSession(
            config, appAttemptBody: appAttemptBody, micSessionFactory: nil,
            micHandlerFactory: makeHandler, appCaptureFactory: makeCapture,
        )
        return TwoChannels(session: session, mic: { mic }, app: { built })
    }

    /// The production app capture records into the session's log, the same
    /// one the microphone records into.
    func testTheProductionAppCaptureSharesTheSessionsLog() throws {
        let channels = makeTwoChannels()
        try channels.session.start()
        defer { _ = channels.session.stop() }

        let app = try XCTUnwrap(channels.app(), "the session built its app capture")
        XCTAssertTrue(try app.eventLog === XCTUnwrap(channels.mic()).eventLog)
        app.handleOutputDeviceChanged()
        XCTAssertTrue(channels.session.captureEvents.events.contains { event in
            event.channel == .app && event.detail.kind == "outputDeviceChange"
        })
    }

    /// The #588 hazard is process-wide: while the app channel has an attempt
    /// in flight, the microphone's default-input change goes in without a
    /// HAL read either.
    func testAnAppAttemptInFlightKeepsTheMicrophoneFromReadingItsDevice() throws {
        let reads = OSAllocatedUnfairLock(initialState: 0)
        var registrar = DefaultInputListenerRegistrar.system
        registrar.readDefaultInputUID = {
            reads.withLock { $0 += 1 }
            return "headset"
        }
        let wedge = DispatchSemaphore(value: 0)
        let wedging = OSAllocatedUnfairLock(initialState: false)
        let attemptBody: () -> AppTapSession? = {
            if wedging.withLock({ $0 }) { wedge.wait() }
            return nil
        }
        let channels = makeTwoChannels(registrar: registrar, appAttemptBody: attemptBody)
        try channels.session.start()
        defer {
            wedge.signal()
            _ = channels.session.stop()
        }
        let app = try XCTUnwrap(channels.app())
        wedging.withLock { $0 = true }
        app.handleOutputDeviceChanged()
        let deadline = Date().addingTimeInterval(5)
        while app.restartArbiter.withLock({ $0.mayReadDeviceState }), Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertFalse(app.restartArbiter.withLock { $0.mayReadDeviceState }, "precondition: the app attempt is in flight")

        let readsBefore = reads.withLock { $0 }
        try XCTUnwrap(channels.mic()).handleDefaultInputDeviceChanged()

        XCTAssertEqual(reads.withLock { $0 }, readsBefore)
        let change = channels.session.captureEvents.events.last { $0.channel == .mic && $0.detail.kind == "defaultInputChange" }
        guard case let .defaultInputChange(_, after)? = change?.detail else {
            XCTFail("the change is recorded all the same")
            return
        }
        XCTAssertNil(after)
    }

    /// A microphone whose first start timed out was stopped by the session,
    /// but the thread it left in coreaudiod is still there: the app's
    /// output-device change goes in without a HAL read.
    func testAMicrophoneFirstStartTimeoutKeepsTheAppFromReadingItsDevice() throws {
        let engine = ScriptedMicSession()
        engine.shouldWedge = true
        defer { engine.release() }
        // Gives up once the attempt is inside the call that wedges.
        let giveUpInsideTheCall: @Sendable (DispatchGroup, TimeInterval) -> Bool = { _, _ in
            XCTWaiter().wait(for: [engine.entered], timeout: 5)
            return false
        }
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let readUID: @Sendable () -> String? = {
            reads.withLock { $0 += 1 }
            return "speakers"
        }
        let countingApp: AppCaptureMaker = { _, body in
            { fd, eventLog in
                AppAudioCapture(
                    pids: [1], outputFileDescriptor: fd, attemptBody: body, eventLog: eventLog,
                    readDefaultOutputUID: readUID, followsDefaultOutput: true,
                )
            }
        }
        let channels = makeTwoChannels(engine: engine, awaitFirstStart: giveUpInsideTheCall, app: countingApp)
        try channels.session.start()
        defer { _ = channels.session.stop() }
        XCTAssertTrue(channels.session.micCaptureStartTimedOut, "precondition: the microphone timed out")
        XCTAssertEqual(reads.withLock { $0 }, 0, "the start notes no output device either")

        try XCTUnwrap(channels.app()).handleOutputDeviceChanged()

        XCTAssertEqual(reads.withLock { $0 }, 0)
        let change = channels.session.captureEvents.events.last { $0.channel == .app && $0.detail.kind == "outputDeviceChange" }
        XCTAssertEqual(change?.detail, .outputDeviceChange(deviceBefore: nil, deviceAfter: nil))
    }
}
