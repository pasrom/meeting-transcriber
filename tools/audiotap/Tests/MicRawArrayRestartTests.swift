@testable import AudioTapLib
@preconcurrency import AVFoundation
import XCTest

@MainActor
final class MicRawArrayRestartTests: XCTestCase {
    /// Buffers of 480 frames at 48 kHz that cover the report window.
    private let buffersPastTheWindow = Int(MicChannelLevelProbe.window * 48000 / 480) + 10

    private func deliverPastTheWindow(_ session: ScriptedMicSession) {
        for _ in 0 ..< buffersPastTheWindow {
            session.deliver()
        }
    }

    /// A factory script step that brings the session up on the built-in
    /// mic's 3ch array.
    private func intoArray() throws -> @Sendable (ScriptedMicSession) -> Void {
        let array = try RawArrayFixture.discrete(3)
        return { session in
            session.format = array
            session.reportedInputDevice = RawArrayFixture.builtInMic
        }
    }

    private func makeHarness() throws -> MicWatchdogHarness {
        let harness = MicWatchdogHarness()
        try harness.factory.script([intoArray()])
        return harness
    }

    /// The field case: the built-in mic starts at 1ch and switches to its 3ch
    /// array mid-recording, which restarts the engine into the same file. It
    /// is the array session's audio that sets the state, and it stays set for
    /// the recording once the device is back at 1ch.
    func testASwitchToTheArrayMidRecordingSetsTheStateOnceItsAudioArrived() throws {
        let harness = try makeHarness()
        defer { harness.tearDown() }
        let handler = try harness.makeHandler()
        let mono = try XCTUnwrap(harness.sessions.first)
        mono.reportedInputDevice = RawArrayFixture.builtInMic
        deliverPastTheWindow(mono)
        XCTAssertFalse(handler.enteredRawArrayState, "the 1ch session is not the array")
        XCTAssertFalse(handler.isOnRawArray)

        harness.postConfigChange(handler)
        settle(handler)
        XCTAssertEqual(harness.sessions.count, 2, "the layout change rebuilt the engine")
        XCTAssertFalse(handler.enteredRawArrayState, "adopted, but no audio yet")
        XCTAssertTrue(handler.isOnRawArray, "the live reading follows the adoption")
        let array = try XCTUnwrap(harness.sessions.last)
        deliverPastTheWindow(array)
        XCTAssertTrue(handler.enteredRawArrayState)

        // The third session comes up at 1ch again.
        harness.postConfigChange(handler)
        settle(handler)
        XCTAssertEqual(harness.sessions.count, 3)
        XCTAssertTrue(handler.enteredRawArrayState, "the track already holds the quiet stretch")
        XCTAssertFalse(handler.isOnRawArray, "the live reading is back to 1ch")
        handler.stop()
    }

    /// A stall releases the engine without adopting another, so no session is
    /// in use and the live reading must not keep saying it is on the array.
    func testAStallReleasingTheArraySessionClearsTheLiveReading() throws {
        let harness = MicWatchdogHarness()
        defer { harness.tearDown() }
        let arrayStep = try intoArray()
        harness.factory.script(Array(repeating: arrayStep, count: 10))
        let handler = try harness.makeHandler()
        harness.postConfigChange(handler)
        settle(handler)
        XCTAssertTrue(handler.isOnRawArray)

        // No buffers at all: the watchdog rebuilds into the array, then stalls.
        harness.clock.advance(by: 120) { settle(handler) }

        XCTAssertEqual(harness.stalls.count, 1)
        XCTAssertFalse(handler.isOnRawArray, "the microphone is released")
        handler.stop()
    }

    /// A restart tears the session in use down before its attempt runs, so
    /// while that attempt is out, wedged here, no session is in use and the
    /// live reading must not still say the array.
    func testATornDownSessionClearsTheLiveReadingWhileItsAttemptIsOut() throws {
        let harness = MicWatchdogHarness()
        defer { harness.tearDown() }
        let arrayStep = try intoArray()
        harness.factory.script([arrayStep, { $0.shouldWedge = true }])
        let handler = try harness.makeHandler()
        harness.postConfigChange(handler)
        settle(handler)
        XCTAssertTrue(handler.isOnRawArray)

        harness.postConfigChange(handler)
        waitForSessions(harness.factory, count: 3)
        let wedged = try XCTUnwrap(harness.sessions.last)
        wait(for: [wedged.entered], timeout: 5)
        settle(handler, drainingRestartQueue: false)

        XCTAssertEqual(harness.gaveUp, 0, "still before the deadline")
        XCTAssertFalse(handler.isOnRawArray, "the array session was torn down")
        handler.stop()
    }

    /// A give-up abandons the microphone track: no session in use either.
    func testAGiveUpAfterTheArrayClearsTheLiveReading() throws {
        let harness = MicWatchdogHarness()
        defer { harness.tearDown() }
        let arrayStep = try intoArray()
        let failing: @Sendable (ScriptedMicSession) -> Void = { $0.shouldThrow = true }
        harness.factory.script([arrayStep] + Array(repeating: failing, count: CaptureRestartRetryPolicy.maxAttempts + 1))
        let handler = try harness.makeHandler()
        harness.postConfigChange(handler)
        settle(handler)
        XCTAssertTrue(handler.isOnRawArray)

        harness.postConfigChange(handler)
        settle(handler)
        harness.clock.advance(by: 60) { settle(handler) }

        XCTAssertEqual(harness.gaveUp, 1)
        XCTAssertFalse(handler.isOnRawArray, "the microphone track was abandoned")
        handler.stop()
    }

    /// An engine that came up on the array and was discarded, because a stop
    /// sealed the session between its return and its adoption, delivered its
    /// buffers while the capture was not running, so none reached the track
    /// and the user must not be told their voice is quiet.
    func testAnAttemptDiscardedBeforeItsAdoptionDoesNotSetTheState() throws {
        let harness = try makeHarness()
        defer { harness.tearDown() }
        let handler = try harness.makeHandler()

        harness.postConfigChange(handler)
        // The attempt returns on the restart queue and posts its adoption to
        // main. Its tap is installed and delivers; then the stop gets to main
        // before the adoption does.
        handler.restartQueue.sync {}
        let candidate = try XCTUnwrap(harness.sessions.last)
        deliverPastTheWindow(candidate)
        handler.stop()
        settle(handler)

        XCTAssertEqual(harness.sessions.count, 2, "the attempt ran")
        XCTAssertFalse(handler.enteredRawArrayState)
        XCTAssertFalse(handler.isOnRawArray, "never adopted, so never the live session")
    }

    /// The device back at 1ch delivers the processed signal at its normal
    /// level. The first loud buffer after the switch must come out as it
    /// arrived, not with the gain the array session had built up.
    func testTheFirstLoudBufferAfterASwitchBackToMonoIsNotBoosted() throws {
        let harness = try makeHarness()
        defer { harness.tearDown() }
        let handler = try harness.makeHandler()
        harness.postConfigChange(handler)
        settle(handler)
        let array = try XCTUnwrap(harness.sessions.last)
        for _ in 0 ..< buffersPastTheWindow {
            array.deliver(sample: 0.001)
        }

        harness.postConfigChange(handler)
        settle(handler)
        let mono = try XCTUnwrap(harness.sessions.last)
        XCTAssertEqual(mono.format.channelCount, 1)
        for _ in 0 ..< 20 {
            mono.deliver(sample: 0.5)
        }
        handler.stop()

        let written = try readWrittenMono(XCTUnwrap(harness.url))
        // 20 mono buffers of 480 frames at 48 kHz are at most 20 x 160 frames
        // at the file rate, so this tail holds every one of them, the first
        // included, and at most the end of the array stretch besides.
        let monoFrames = 20 * 160
        let tail = written.suffix(monoFrames)
        XCTAssertLessThanOrEqual(tail.map(abs).max() ?? 1, 0.55, "no mono sample was boosted, the first buffer's neither")
        XCTAssertEqual(tail.suffix(160).map(abs).max() ?? 0, 0.5, accuracy: 0.05, "and the mono audio arrived")
        // The array stretch before it was boosted: 0.001 in, the initial gain on top.
        let arrayStretch = written.dropLast(monoFrames).suffix(1000)
        let boosted = 0.001 * powf(10, MicRawArrayGain.initialGainDB / 20)
        XCTAssertEqual(arrayStretch.map(abs).reduce(0, +) / Float(arrayStretch.count), boosted, accuracy: boosted * 0.2)
    }

    /// A restart in the middle of a call starts the new array session at the
    /// gain the one before it earned, not back at the default, and that gain
    /// is what the recording reports.
    func testAnArraySessionAfterARestartStartsAtTheGainTheOneBeforeEarned() throws {
        let harness = MicWatchdogHarness()
        defer { harness.tearDown() }
        let arrayStep = try intoArray()
        harness.factory.script([arrayStep, arrayStep])
        let handler = try harness.makeHandler()
        harness.postConfigChange(handler)
        settle(handler)
        let first = try XCTUnwrap(harness.sessions.last)
        // 0.001 wants 32 dB, so the first session settles at about 34.
        deliverBursts(seconds: 25) { level, seconds in
            for _ in 0 ..< Int(seconds * 100) {
                first.deliver(sample: level)
            }
        }

        harness.postConfigChange(handler)
        settle(handler)
        XCTAssertEqual(harness.sessions.count, 3)
        let second = try XCTUnwrap(harness.sessions.last)
        // Below the speech gate's reach: the gain stays at its start.
        for _ in 0 ..< 100 {
            second.deliver(sample: 0.001)
        }
        handler.stop()

        let settled = try XCTUnwrap(handler.rawArraySettledGain)
        XCTAssertEqual(settled.gainDB, 34, accuracy: 0.5)
        let tail = try readWrittenMono(XCTUnwrap(harness.url)).suffix(800)
        let expected = 0.001 * powf(10, settled.gainDB / 20)
        XCTAssertEqual(tail.map(abs).reduce(0, +) / Float(tail.count), expected, accuracy: expected * 0.1)
    }
}
