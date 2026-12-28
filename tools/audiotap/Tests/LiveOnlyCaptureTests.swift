@testable import AudioTapLib
@preconcurrency import AVFoundation
import XCTest

/// A caption-only session feeds its live sinks and writes no file.
@available(macOS 14.2, *)
@MainActor
final class LiveOnlyCaptureTests: XCTestCase {
    private final class BufferCount: @unchecked Sendable {
        private let lock = NSLock()
        private var stored = 0
        var value: Int {
            lock.withLock { stored }
        }

        func add() {
            lock.withLock { stored += 1 }
        }
    }

    func testALiveOnlyMicrophoneFeedsItsSinkWithoutAFile() throws {
        let factory = ScriptedSessionFactory()
        let received = BufferCount()
        let micURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("live_only_mic_\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: micURL) }
        var handedURL: URL? = URL(fileURLWithPath: "/unset")
        var built: MicCaptureHandler?
        let config = AudioCaptureConfiguration(
            pids: [], appOutputURL: nil, micOutputURL: micURL, sampleRate: 48000, channels: 2,
            micLiveSink: { _ in received.add() },
            liveOnlyChannels: .mic,
        )
        let makeHandler: (URL?, CaptureEventLog) -> MicCaptureHandler = { url, eventLog in
            handedURL = url
            let handler = MicCaptureHandler(
                outputURL: url, liveSink: config.micLiveSink,
                sessionFactory: { factory.make() },
                eventLog: eventLog,
            )
            built = handler
            return handler
        }
        let session = AudioCaptureSession(
            config, appAttemptBody: nil, micSessionFactory: nil, micHandlerFactory: makeHandler,
        )

        try session.start()
        let mic = try XCTUnwrap(built, "a live-only microphone is opened")
        try XCTUnwrap(factory.sessions.first).deliver()

        XCTAssertNil(handedURL, "the handler gets no file to write")
        XCTAssertNil(mic.outputFile, "and creates none")
        XCTAssertFalse(FileManager.default.fileExists(atPath: micURL.path))
        XCTAssertEqual(received.value, 1, "the buffer still reaches the live sink")
        XCTAssertTrue(session.hasOpenMic)
        let result = session.stop()
        XCTAssertNil(result.appAudioFileURL)
        XCTAssertNil(result.micAudioFileURL)
        XCTAssertEqual(result.micDelay, 0)
        XCTAssertTrue(result.micMuteIntervals.isEmpty)
    }

    func testALiveOnlyAppCaptureForwardsWithoutAFileAndSkipsGapFill() {
        let received = BufferCount()
        let sink: LiveAudioSink = { _ in received.add() }
        let capture = AppAudioCapture(
            pids: [], outputFileDescriptor: nil, liveSink: sink,
        )
        let stereo = [Float](repeating: 0.25, count: 48000 * 2)
        let t0 = mach_absolute_time()
        let t1 = t0 + secondsToMachTicks(3.0)

        capture.resampleForwardAndWrite(
            fd: nil, interleaved: stereo,
            inputRate: 48000, inputChannels: 2, times: AppBufferTimes(stamped: t0, arrived: mach_absolute_time()),
        )
        capture.resampleForwardAndWrite(
            fd: nil, interleaved: stereo,
            inputRate: 48000, inputChannels: 2, times: AppBufferTimes(stamped: t1, arrived: mach_absolute_time()),
        )

        XCTAssertEqual(received.value, 2)
        XCTAssertTrue(
            capture.timelineAnchor.anchorBeforeFirstBuffer(atHostSeconds: 0),
            "live-only capture returns before touching timelineAnchor or building gap-fill silence",
        )
    }

    /// The session opens a live-only app tap with a nil file descriptor and creates no file.
    func testALiveOnlyAppChannelOpensItsTap() throws {
        var attempts = 0
        let attempt: () -> AppTapSession? = {
            attempts += 1
            return nil
        }
        let appURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("live_only_app_\(UUID().uuidString).raw")
        defer { try? FileManager.default.removeItem(at: appURL) }
        let session = AudioCaptureSession(
            AudioCaptureConfiguration(
                pids: [42], appOutputURL: appURL, micOutputURL: nil, sampleRate: 48000, channels: 2,
                appLiveSink: { _ in }, liveOnlyChannels: .app,
            ),
            appAttemptBody: attempt, micSessionFactory: nil,
        )

        try session.start()
        defer { _ = session.stop() }

        XCTAssertEqual(attempts, 1)
        XCTAssertNil(session.appCapture?.outputFileDescriptor)
        XCTAssertFalse(FileManager.default.fileExists(atPath: appURL.path))
    }

    /// As in a recording, a microphone that fails leaves the live-only app tap running.
    func testALiveOnlyMicrophoneThatFailsLeavesTheAppTap() {
        let engine = ScriptedMicSession()
        engine.shouldThrow = true
        let makeEngine: () -> any MicEngineSessionProviding = { engine }
        let waitForTheStart: @Sendable (DispatchGroup, TimeInterval) -> Bool = { done, _ in
            done.wait()
            return true
        }
        let makeHandler: (URL?, CaptureEventLog) -> MicCaptureHandler = { url, eventLog in
            MicCaptureHandler(
                outputURL: url, sessionFactory: makeEngine, awaitFirstStart: waitForTheStart, eventLog: eventLog,
            )
        }
        let session = AudioCaptureSession(
            AudioCaptureConfiguration(
                pids: [42], appOutputURL: nil, micOutputURL: nil, sampleRate: 48000, channels: 2,
                appLiveSink: { _ in }, micLiveSink: { _ in }, liveOnlyChannels: [.app, .mic],
            ),
            appAttemptBody: { nil }, micSessionFactory: nil, micHandlerFactory: makeHandler,
        )

        XCTAssertNoThrow(try session.start())
        _ = session.stop()
    }

    /// A live-only channel writes no file even when handed a URL, and opens only for a sink.
    func testLiveOnlyChannelsOpenForTheirSinksAlone() {
        func config(_ channels: LiveOnlyChannels, sinks: Bool = true) -> AudioCaptureConfiguration {
            let ignore: LiveAudioSink = { _ in }
            let sink = sinks ? ignore : nil
            return AudioCaptureConfiguration(
                pids: [], appOutputURL: URL(fileURLWithPath: "/tmp/app.wav"),
                micOutputURL: URL(fileURLWithPath: "/tmp/mic.wav"), sampleRate: 48000, channels: 2,
                appLiveSink: sink, micLiveSink: sink,
                liveOnlyChannels: channels,
            )
        }
        XCTAssertNil(config(.app).appOutputURL)
        XCTAssertNil(config(.mic).micOutputURL)
        XCTAssertTrue(config([.app, .mic]).capturesApp && config([.app, .mic]).capturesMic)
        XCTAssertFalse(config([.app, .mic], sinks: false).capturesApp)
        XCTAssertFalse(config([.app, .mic], sinks: false).capturesMic)
    }

    /// Live-only channels with no sinks are refused before touching any hardware.
    func testLiveOnlyChannelsWithoutSinksAreRefused() {
        let session = AudioCaptureSession(AudioCaptureConfiguration(
            pids: [42], appOutputURL: nil, micOutputURL: nil, sampleRate: 48000, channels: 2,
            liveOnlyChannels: [.app, .mic],
        ))

        XCTAssertThrowsError(try session.start()) { error in
            XCTAssertEqual(error as? AudioCaptureSessionError, .noTracksRequested)
            XCTAssertFalse(error.localizedDescription.isEmpty)
        }
    }

    /// Mixed mode (app recorded + mic live-only, or app live-only + mic recorded) is rejected without opening files.
    func testMixedRecordedAndLiveOnlyChannelsAreRejected() {
        let appURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("mixed_app_\(UUID().uuidString).raw")
        let micURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("mixed_mic_\(UUID().uuidString).wav")
        defer {
            try? FileManager.default.removeItem(at: appURL)
            try? FileManager.default.removeItem(at: micURL)
        }

        let appRecordedMicLive = AudioCaptureSession(
            AudioCaptureConfiguration(
                pids: [42], appOutputURL: appURL, micOutputURL: nil, sampleRate: 48000, channels: 2,
                micLiveSink: { _ in }, liveOnlyChannels: .mic,
            ),
            appAttemptBody: { XCTFail("must not open tap"); return nil },
            micSessionFactory: { XCTFail("must not open mic"); return ScriptedMicSession() },
        )
        XCTAssertThrowsError(try appRecordedMicLive.start()) { error in
            XCTAssertEqual(error as? AudioCaptureSessionError, .mixedRecordedAndLiveOnlyTracks)
            XCTAssertFalse(error.localizedDescription.isEmpty)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: appURL.path))

        let appLiveMicRecorded = AudioCaptureSession(
            AudioCaptureConfiguration(
                pids: [42], appOutputURL: nil, micOutputURL: micURL, sampleRate: 48000, channels: 2,
                appLiveSink: { _ in }, liveOnlyChannels: .app,
            ),
            appAttemptBody: { XCTFail("must not open tap"); return nil },
            micSessionFactory: { XCTFail("must not open mic"); return ScriptedMicSession() },
        )
        XCTAssertThrowsError(try appLiveMicRecorded.start()) { error in
            XCTAssertEqual(error as? AudioCaptureSessionError, .mixedRecordedAndLiveOnlyTracks)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: micURL.path))
    }

    /// A live-only session keeps both the capture event log and the delivery
    /// watch: buffers arriving at the wrong rate rebuild the engine, and the
    /// restart is recorded in the session's log with `trackSeconds: 0`.
    func testALiveOnlySessionRebuildsOnWrongDeliveryRateAndRecordsTheRestart() throws {
        let harness = MicWatchdogHarness()
        defer { harness.tearDown() }
        harness.factory.scriptFirst { session in
            session.format = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)! // swiftlint:disable:this force_unwrapping
        }
        harness.factory.script([{ session in
            session.format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1)! // swiftlint:disable:this force_unwrapping
        }])

        let received = BufferCount()
        let factory = harness.factory
        let clock = harness.clock
        let makeEngine: () -> any MicEngineSessionProviding = { factory.make() }
        let config = AudioCaptureConfiguration(
            pids: [], appOutputURL: nil, micOutputURL: nil, sampleRate: 48000, channels: 2,
            micLiveSink: { _ in received.add() }, liveOnlyChannels: .mic,
        )
        var built: MicCaptureHandler?
        let makeHandler: (URL?, CaptureEventLog) -> MicCaptureHandler = { url, eventLog in
            let handler = MicCaptureHandler(
                outputURL: url, liveSink: config.micLiveSink, sessionFactory: makeEngine,
                scheduleOnMain: clock.scheduler, clock: clock.reading, eventLog: eventLog,
            )
            built = handler
            return handler
        }
        let session = AudioCaptureSession(
            config, appAttemptBody: nil, micSessionFactory: nil, micHandlerFactory: makeHandler,
        )
        try session.start()
        let mic = try XCTUnwrap(built)

        deliverSegments(harness, mic: mic, [(seconds: 5, rate: 16000), (seconds: 6, rate: 48000)])

        XCTAssertEqual(harness.sessions.count, 2, "wrong delivery rate still rebuilds a live-only microphone")
        XCTAssertNil(mic.outputFile)
        XCTAssertGreaterThan(received.value, 0)
        _ = session.stop()

        let events = session.captureEvents.events
        XCTAssertEqual(
            events.map(\.detail),
            [.engineStart(sampleRate: 16000), .restart(.deliveryRateChange), .engineStart(sampleRate: 48000)],
        )
        XCTAssertEqual(events.map(\.channel), [.mic, .mic, .mic])
        XCTAssertEqual(events.map(\.trackSeconds), [0, 0, 0])
    }

    private func deliverSegments(
        _ harness: MicWatchdogHarness,
        mic: MicCaptureHandler,
        _ segments: [(seconds: Double, rate: Double)],
    ) {
        let hostBase = mach_absolute_time()
        var hostSeconds = 0.0
        for (seconds, rate) in segments {
            let origin = hostSeconds
            var frames = 0
            var elapsed = 0.0
            while elapsed < seconds - 1e-9 {
                let stepEnd = min(elapsed + 0.1, seconds)
                while Double(frames) / rate < stepEnd {
                    let stamp = hostBase + harness.ticks(origin + Double(frames) / rate)
                    harness.sessions.last?.deliver(hostTime: stamp, sample: 0.1)
                    frames += 480
                }
                harness.clock.advance(by: stepEnd - elapsed) { settle(mic) }
                settle(mic)
                elapsed = stepEnd
            }
            hostSeconds = origin + Double(frames) / rate
        }
    }
}
