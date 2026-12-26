import AudioTapLib
@preconcurrency import AVFoundation
@testable import MeetingTranscriber
import os
@testable import Pipeline
import XCTest

/// What the microphone probe makes of an input: which outcome each behaviour
/// leads to, when it opens the input again, and that every opened one is closed
/// once. The input itself is `MicInputProbe`, tested in AudioTapLib on scripted
/// devices.
@MainActor
final class MicProbeInputTests: XCTestCase {
    // MARK: - Outcomes

    /// An authorized microphone that is muted or virtual delivers zeros.
    func testSilenceCountsAsDelivered() async throws {
        let microphone = try ScriptedMicrophone(.delivers)
        let outcome = await probe(microphone)

        XCTAssertEqual(outcome, .answered(bufferCount: 1))
        await assertEachClosedOnce(microphone, openings: 1)
    }

    func testAnInputThatOpensAndDeliversNothingAnswersWithNothing() async throws {
        let microphone = try ScriptedMicrophone(.deliversNothing)
        let outcome = await probe(microphone, limits: MicProbeLimits(audio: 0.1))

        XCTAssertEqual(outcome, .answered(bufferCount: 0))
        await assertEachClosedOnce(microphone, openings: 1)
    }

    func testAnInputThatDoesNotOpenAnswersWithNothing() async throws {
        let microphone = try ScriptedMicrophone(.fails(.notOpened(MicCaptureError.noInputDevice)))
        let outcome = await probe(microphone)

        XCTAssertEqual(outcome, .answered(bufferCount: 0))
        XCTAssertEqual(microphone.closes, [0])
    }

    /// The remedy for a broken microphone is to toggle the permission, which
    /// changes nothing about the samples a device delivers.
    func testSamplesTheRecorderDoesNotReadAreNoAnswer() async throws {
        let microphone = try ScriptedMicrophone(.fails(.unsupportedSampleFormat))
        let outcome = await probe(microphone)

        XCTAssertEqual(outcome, .didNotAnswer)
        XCTAssertEqual(microphone.closes, [0])
    }

    func testADeviceThatDeliveredBeforeItChangedIsAnAnswer() async throws {
        let microphone = try ScriptedMicrophone(.deliversAndChanges)
        let outcome = await probe(microphone)

        XCTAssertEqual(outcome, .answered(bufferCount: 1))
        await assertEachClosedOnce(microphone, openings: 1)
    }

    // MARK: - A device that changes

    /// Its audio is held back until it is opened again. No run lives to see the
    /// limits here, so the change alone has to end the wait.
    func testAChangedDeviceIsOpenedAgainAtOnce() async throws {
        let microphone = try ScriptedMicrophone(.changes, .delivers)
        let outcome = await probe(microphone, limits: MicProbeLimits(audio: 3600, total: 3600, settle: 0.05))

        XCTAssertEqual(outcome, .answered(bufferCount: 1))
        await assertEachClosedOnce(microphone, openings: 2)
    }

    /// The old input keeps a headset in its call profile until the new one is
    /// open. Closed first, the headset could turn back and change once more.
    func testTheChangedInputIsClosedOnlyOnceTheNextOneIsOpen() async throws {
        let microphone = try ScriptedMicrophone(.changes, .delivers)
        let outcome = await PermissionHealthCheck.probeMicrophone(
            on: BringUpLane(label: "test.mic-probe.input-order"), limits: MicProbeLimits(settle: 0.05),
        ) { onAudio in
            // Time for a close that does not wait for this opening to show.
            if !microphone.closes.isEmpty { Thread.sleep(forTimeInterval: 0.3) }
            return try microphone.open(onAudio)
        }
        XCTAssertEqual(outcome, .answered(bufferCount: 1))
        await assertEachClosedOnce(microphone, openings: 2)

        let events = microphone.events
        let reopened = try XCTUnwrap(events.firstIndex(of: .opened(1)))
        let closed = try XCTUnwrap(events.firstIndex(of: .closed(0)))
        XCTAssertLessThan(reopened, closed, "\(events)")
    }

    func testADeviceCaughtInTheMiddleOfAChangeIsOpenedAgain() async throws {
        let microphone = try ScriptedMicrophone(.fails(.deviceChanging), .delivers)
        let outcome = await probe(microphone)

        XCTAssertEqual(outcome, .answered(bufferCount: 1))
        await waitFor(microphone.closes == [0, 1], timeout: regressionCeiling)
        XCTAssertEqual(microphone.closes, [0, 1])
    }

    func testADeviceThatKeepsChangingIsGivenUpWithoutAnAnswer() async throws {
        let microphone = try ScriptedMicrophone(.changes)
        let outcome = await probe(
            microphone, limits: MicProbeLimits(audio: 3600, total: 3600, openings: 3, settle: 0.05),
        )

        XCTAssertEqual(outcome, .didNotAnswer)
        await assertEachClosedOnce(microphone, openings: 3)
    }

    /// Opening it again would only take the headset through another change.
    func testADeviceThatGoesBackAndDeliversIsNotOpenedAgain() async throws {
        let microphone = try ScriptedMicrophone(.changesGoesBackAndDelivers)
        let outcome = await probe(microphone, limits: MicProbeLimits(audio: 3600, total: 3600, settle: 3600))

        XCTAssertEqual(outcome, .answered(bufferCount: 1))
        await assertEachClosedOnce(microphone, openings: 1)
    }

    // MARK: - Limits

    /// Broken means nothing came for the whole wait, not for what was left.
    func testAWaitCutShortByTheTotalIsNoAnswer() async throws {
        let microphone = try ScriptedMicrophone(.deliversNothing)
        let outcome = await probe(microphone, limits: MicProbeLimits(audio: 3600, total: 0.2))

        XCTAssertEqual(outcome, .didNotAnswer)
        await assertEachClosedOnce(microphone, openings: 1)
    }

    /// An opening that got only what the total had left would look like a stuck
    /// audio server when it is merely slow, and lock out the next probe.
    func testTheInputIsNotOpenedAgainWithoutTimeForAFullOpening() async throws {
        let slow = DispatchSemaphore(value: 0)
        defer { slow.signal() }
        let microphone = try ScriptedMicrophone(.changes)
        let openings = OSAllocatedUnfairLock(initialState: 0)
        let lane = BringUpLane(label: "test.mic-probe.input-total")
        let outcome = await PermissionHealthCheck.probeMicrophone(
            on: lane, limits: MicProbeLimits(start: 5, total: 0.4, settle: 0.05),
        ) { onAudio in
            if openings.withLock({ $0 += 1; return $0 }) > 1 { slow.wait() }
            return try microphone.open(onAudio)
        }

        XCTAssertEqual(outcome, .didNotAnswer)
        XCTAssertFalse(lane.isWedged, "the next probe would be refused")
        XCTAssertEqual(openings.withLock { $0 }, 1)
        await assertEachClosedOnce(microphone, openings: 1)
    }

    func testTheAnswerDoesNotWaitForTheClose() async throws {
        let parked = DispatchSemaphore(value: 0)
        let microphone = try ScriptedMicrophone(.delivers) { parked.wait() }
        let outcome = await probe(microphone)
        XCTAssertEqual(outcome, .answered(bufferCount: 1))
        parked.signal()
    }

    func testACancelledProbeEndsWithoutAnAnswerAndClosesTheInput() async throws {
        let microphone = try ScriptedMicrophone(.deliversNothing)
        let call = start(microphone, limits: MicProbeLimits(audio: 3600, total: 7200))
        await waitFor(microphone.closes == [0], timeout: regressionCeiling)
        call.cancel()

        let outcome = await value(of: call)
        XCTAssertEqual(outcome, .didNotAnswer)
        await assertEachClosedOnce(microphone, openings: 1)
    }

    func testAnInputThatOpensAfterTheDeadlineIsNoAnswerAndIsClosed() async throws {
        let gate = DispatchSemaphore(value: 0)
        let microphone = try ScriptedMicrophone(.delivers)
        let outcome = await PermissionHealthCheck.probeMicrophone(
            on: BringUpLane(label: "test.mic-probe.input-late"), limits: MicProbeLimits(start: 0.2),
        ) { onAudio in
            gate.wait()
            return try microphone.open(onAudio)
        }
        XCTAssertEqual(outcome, .didNotAnswer)
        XCTAssertEqual(microphone.closes, [])

        gate.signal()
        await assertEachClosedOnce(microphone, openings: 1)
    }

    /// Opening a Bluetooth headset returns before the headset has switched into
    /// its call profile, so the wait for audio has to cover that switch.
    func testTheProbeWaitsForAudioAsLongAsARecordingDoes() {
        XCTAssertEqual(PermissionHealthCheck.probeTimeout, MicStartLimits.firstBufferDeadline)
        XCTAssertEqual(MicStartLimits.firstBufferDeadline, 3)
    }

    /// `POST /v1/record` runs this check and then waits for the start. A client
    /// that gives up first reports a failure for a start that then succeeds, so
    /// `mt-cli` waits longer than the 28 s here: its own test holds
    /// `RPCClient.controlTimeoutSeconds` above the same number, because neither
    /// package can see the other's constants. Change both together.
    func testTheCheckAndTheStartFitIntoTheClientsPatience() {
        let limits = MicProbeLimits()
        XCTAssertGreaterThanOrEqual(limits.total, limits.start + limits.audio, "a slow opening leaves a full wait for audio")
        XCTAssertLessThanOrEqual(limits.total + WatchingController.defaultStartJoinTimeout / .seconds(1), 28)
    }

    // MARK: - Prompts

    /// Opening an input raises the permission prompt when nobody was asked
    /// yet, and delivers silence, which counts as audio, when access was
    /// refused. So only an authorized microphone is ever opened.
    func testAMicrophoneThatIsNotAuthorizedIsNeverOpened() async {
        let expected: [(AVAuthorizationStatus, PermissionStatus)] = [
            (.notDetermined, .notDetermined), (.denied, .denied), (.restricted, .denied),
        ]
        for (authorization, verdict) in expected {
            let probes = OSAllocatedUnfairLock(initialState: 0)
            let status = await PermissionHealthCheck.checkMicrophoneLive(
                probeIfAuthorized: true,
                authorizationStatus: authorization,
                lastAnswered: OSAllocatedUnfairLock(initialState: nil),
                hasInputDevice: { true },
                probe: {
                    probes.withLock { $0 += 1 }
                    return .answered(bufferCount: 1)
                },
            )
            XCTAssertEqual(status, verdict)
            XCTAssertEqual(probes.withLock { $0 }, 0)
        }
    }

    // MARK: - Helpers

    private func start(_ microphone: ScriptedMicrophone, limits: MicProbeLimits) -> Task<MicProbeOutcome, Never> {
        Task {
            await PermissionHealthCheck.probeMicrophone(
                on: BringUpLane(label: "test.mic-probe.input"), limits: limits,
            ) { try microphone.open($0) }
        }
    }

    /// Nil for a probe that is still out after `regressionCeiling`.
    private func probe(
        _ microphone: ScriptedMicrophone, limits: MicProbeLimits = MicProbeLimits(),
    ) async -> MicProbeOutcome? {
        await value(of: start(microphone, limits: limits))
    }

    private func assertEachClosedOnce(
        _ microphone: ScriptedMicrophone, openings: Int, file: StaticString = #filePath, line: UInt = #line,
    ) async {
        let expected = Array(repeating: 1, count: openings)
        await waitFor(microphone.closes == expected, timeout: regressionCeiling)
        XCTAssertEqual(microphone.closes, expected, file: file, line: line)
    }
}

/// A default input without a device: each opening behaves as scripted, the last
/// one's behaviour repeats, closes are counted per opening, and `events` has
/// the order of both.
///
/// Unchecked: the buffer is written once in `init` and only read afterwards.
private final class ScriptedMicrophone: @unchecked Sendable {
    enum Opening {
        case delivers, deliversNothing, deliversAndChanges, changes, changesGoesBackAndDelivers
        case fails(MicInputProbe.Failure)
    }

    enum Event: Equatable {
        case opened(Int), closed(Int)
    }

    private let script: [Opening]
    private let silence: AVAudioPCMBuffer
    private let whileClosing: @Sendable () -> Void
    private let counted = OSAllocatedUnfairLock<[Int]>(initialState: [])
    private let ordered = OSAllocatedUnfairLock<[Event]>(initialState: [])

    init(_ script: Opening..., whileClosing: @escaping @Sendable () -> Void = {}) throws {
        self.script = script
        self.whileClosing = whileClosing
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1))
        silence = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480))
        silence.frameLength = 480
    }

    /// How often each opening was closed, in order.
    var closes: [Int] {
        counted.withLock { $0 }
    }

    var events: [Event] {
        ordered.withLock { $0 }
    }

    func open(_ onAudio: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws -> ProbedInput {
        let index = counted.withLock { closes in
            closes.append(0)
            return closes.count - 1
        }
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let isHoldingAudioBack: @Sendable () -> Bool
        switch script[min(index, script.count - 1)] {
        case let .fails(failure):
            throw failure

        case .delivers:
            onAudio(silence)
            isHoldingAudioBack = { false }

        case .deliversNothing:
            isHoldingAudioBack = { false }

        case .deliversAndChanges:
            onAudio(silence)
            isHoldingAudioBack = { true }

        case .changes:
            isHoldingAudioBack = { true }

        case .changesGoesBackAndDelivers:
            isHoldingAudioBack = { [self] in
                // Seen as changed once; from then on it is back, with audio.
                guard reads.withLock({ $0 += 1; return $0 }) == 1 else { return false }
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { [self] in onAudio(silence) }
                return true
            }
        }
        ordered.withLock { $0.append(.opened(index)) }
        return ProbedInput(isHoldingAudioBack: isHoldingAudioBack) { [self] in
            whileClosing()
            ordered.withLock { $0.append(.closed(index)) }
            counted.withLock { $0[index] += 1 }
        }
    }
}
