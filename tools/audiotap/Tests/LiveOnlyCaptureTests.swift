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
        var handedURL: URL? = URL(fileURLWithPath: "/unset")
        var built: MicCaptureHandler?
        let config = AudioCaptureConfiguration(
            pids: [], appOutputURL: nil, micOutputURL: nil, sampleRate: 48000, channels: 2,
            micLiveSink: { _ in received.add() },
            liveOnlyChannels: .mic,
        )
        let makeHandler: (URL?) -> MicCaptureHandler = { url in
            handedURL = url
            let handler = MicCaptureHandler(
                outputURL: url, liveSink: config.micLiveSink,
                sessionFactory: { factory.make() }, // swiftlint:disable:this trailing_closure
            )
            built = handler
            return handler
        }
        let session = AudioCaptureSession(
            config, appAttemptBody: nil, micSessionFactory: nil, micHandlerFactory: makeHandler,
        )

        try session.start()
        defer { _ = session.stop() }
        let mic = try XCTUnwrap(built, "a live-only microphone is opened")
        try XCTUnwrap(factory.sessions.first).deliver()

        XCTAssertNil(handedURL, "the handler gets no file to write")
        XCTAssertNil(mic.outputFile, "and creates none")
        XCTAssertEqual(received.value, 1, "the buffer still reaches the live sink")
        XCTAssertTrue(session.hasOpenMic)
    }

    func testALiveOnlyAppCaptureForwardsWithoutAFile() {
        let received = BufferCount()
        let sink: LiveAudioSink = { _ in received.add() }
        let capture = AppAudioCapture(
            pids: [], outputFileDescriptor: AppAudioCapture.noOutputFile, liveSink: sink,
        )
        let stereo = [Float](repeating: 0.25, count: 48000 * 2)

        capture.resampleForwardAndWrite(
            fd: AppAudioCapture.noOutputFile, interleaved: stereo,
            inputRate: 48000, inputChannels: 2, hostTicks: mach_absolute_time(),
        )

        XCTAssertEqual(received.value, 1)
    }

    /// The session opens a live-only app tap, which has no file handle to write.
    func testALiveOnlyAppChannelOpensItsTap() throws {
        var attempts = 0
        let attempt: () -> AppTapSession? = {
            attempts += 1
            return nil
        }
        let session = AudioCaptureSession(
            AudioCaptureConfiguration(
                pids: [], appOutputURL: nil, micOutputURL: nil, sampleRate: 48000, channels: 2,
                appLiveSink: { _ in }, liveOnlyChannels: .app, appTapScope: .systemWide,
            ),
            appAttemptBody: attempt, micSessionFactory: nil,
        )

        try session.start()
        defer { _ = session.stop() }

        XCTAssertEqual(attempts, 1)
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
        let makeHandler: (URL?) -> MicCaptureHandler = { url in
            MicCaptureHandler(outputURL: url, sessionFactory: makeEngine, awaitFirstStart: waitForTheStart)
        }
        let session = AudioCaptureSession(
            AudioCaptureConfiguration(
                pids: [], appOutputURL: nil, micOutputURL: nil, sampleRate: 48000, channels: 2,
                appLiveSink: { _ in }, micLiveSink: { _ in }, liveOnlyChannels: [.app, .mic],
                appTapScope: .systemWide,
            ),
            appAttemptBody: { nil }, micSessionFactory: nil, micHandlerFactory: makeHandler,
        )

        XCTAssertNoThrow(try session.start())
        _ = session.stop()
    }

    func testTheSessionHandsTheTapScopeToTheAppCapture() {
        func capture(_ scope: AppTapScope) -> AppAudioCapture {
            AudioCaptureSession.makeAppCapture(
                AudioCaptureConfiguration(
                    pids: [], appOutputURL: nil, micOutputURL: nil, sampleRate: 48000, channels: 2,
                    liveOnlyChannels: .app, appTapScope: scope,
                ),
                fileDescriptor: AppAudioCapture.noOutputFile,
                attemptBody: nil,
            )
        }
        XCTAssertEqual(capture(.systemWide).tapScope, .systemWide)
        XCTAssertEqual(capture(.processes).tapScope, .processes)
    }

    /// A system-wide tap excludes this process, so the app's own playback never
    /// reaches it, and taps no process the diagnostics or the watchdog would read.
    func testASystemWideTapExcludesThisProcessAndTargetsNone() throws {
        let capture = AudioCaptureSession.makeAppCapture(
            AudioCaptureConfiguration(
                pids: [], appOutputURL: nil, micOutputURL: nil, sampleRate: 48000, channels: 2,
                silentTrackWatchdog: true, appLiveSink: { _ in }, liveOnlyChannels: .app, appTapScope: .systemWide,
            ),
            fileDescriptor: AppAudioCapture.noOutputFile,
            attemptBody: nil,
        )

        let tap = try capture.makeTapDescription(for: capture.tapTargets(), ownProcess: 7)
        XCTAssertEqual(tap.processes, [7])
        XCTAssertTrue(tap.isExclusive)
        XCTAssertThrowsError(
            try capture.makeTapDescription(for: [], ownProcess: nil), "no process object: refused, not unexcluded",
        )
        XCTAssertEqual(try capture.tapTargets(), [])
        XCTAssertFalse(capture.silentTrackWatchdog, "no tapped process to read")
    }

    /// Where the host registers this process, the default excludes it.
    func testASystemWideTapExcludesThisProcessByDefault() throws {
        let own = try XCTUnwrap(
            AppAudioCapture.translatePID(getpid()) ?? { throw XCTSkip("no process object on this host") }(),
        )
        let capture = AudioCaptureSession.makeAppCapture(
            AudioCaptureConfiguration(
                pids: [], appOutputURL: nil, micOutputURL: nil, sampleRate: 48000, channels: 2,
                appLiveSink: { _ in }, liveOnlyChannels: .app, appTapScope: .systemWide,
            ),
            fileDescriptor: AppAudioCapture.noOutputFile,
            attemptBody: nil,
        )
        XCTAssertEqual(try capture.makeTapDescription(for: []).processes, [own])
    }

    func testASystemWideTapIsRefusedWhenThisProcessCannotBeExcluded() {
        XCTAssertThrowsError(try AppAudioCapture.selfExclusion(nil))
        XCTAssertEqual(try AppAudioCapture.selfExclusion(7), 7)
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
        XCTAssertNotNil(config(.app).micOutputURL, "the other channel still records")
        XCTAssertNil(config(.mic).micOutputURL)
        XCTAssertTrue(config([.app, .mic]).capturesApp && config([.app, .mic]).capturesMic)
        XCTAssertFalse(config([.app, .mic], sinks: false).capturesApp)
        XCTAssertFalse(config([.app, .mic], sinks: false).capturesMic)
    }
}
