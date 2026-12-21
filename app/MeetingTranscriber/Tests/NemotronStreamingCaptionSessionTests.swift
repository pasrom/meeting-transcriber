import AudioTapLib
@testable import MeetingTranscriber
@testable import SpeechProcessing
import XCTest

/// Unit tests for `NemotronStreamingCaptionSession` — the VAD-driven German
/// streaming caption session. Both collaborators are injected as seams so the
/// finalization logic is exercised without loading the ~1.5 GB Nemotron models
/// or the Silero VAD: a scripted `UtteranceBoundaryDetecting` decides when
/// `speechStart`/`speechEnd` fire, and a `MockNemotronManager` models the real
/// manager's contract — `latestTranscript()` returns the in-progress partial,
/// and `finish()` returns the complete utterance text AND clears it (so the
/// next utterance starts fresh, as the real `finish()` clears its token
/// accumulation while keeping encoder state).
final class NemotronStreamingCaptionSessionTests: XCTestCase {
    /// 4096 non-silent samples = one VAD chunk at 16 kHz (~256 ms).
    private func chunkBuffer(value: Float = 0.1) -> LiveAudioBuffer {
        LiveAudioBuffer(
            samples: [Float](repeating: value, count: 4096),
            channelCount: 1,
            sampleRate: 16000,
            hostTime: 0,
        )
    }

    private func makeSession(
        manager: MockNemotronManager,
        detector: ScriptedBoundaryDetector,
        recorder: EventRecorder,
    ) -> NemotronStreamingCaptionSession {
        let sink: StreamingTranscriber.EventSink = { recorder.record($0) }
        return NemotronStreamingCaptionSession(
            manager: manager,
            detector: detector,
            channelLabel: "mic",
            onEvent: sink,
        )
    }

    private func finals(_ events: [StreamingTranscriber.Event]) -> [(text: String, audio: [Float])] {
        events.compactMap { event in
            if case let .finalized(text, audio) = event { return (text, audio) }
            return nil
        }
    }

    private func partials(_ events: [StreamingTranscriber.Event]) -> [String] {
        events.compactMap { event in
            if case let .partial(text) = event { return text }
            return nil
        }
    }

    /// A VAD `speechEnd` finalizes the in-progress utterance via `finish()`,
    /// emitting the complete transcript paired with the buffered speech audio
    /// (so the controller's event sink can derive a speaker embedding).
    func testSpeechEndFinalizesUtteranceWithSpeechAudio() async {
        let manager = MockNemotronManager()
        await manager.setFinish("hallo welt")
        let recorder = EventRecorder()
        // start + 3×none = 4 chunks of speech (16384 samples ≈ 1.02 s) clears
        // the 1 s noise minimum; the speechEnd chunk commits but isn't appended.
        let session = makeSession(
            manager: manager,
            detector: ScriptedBoundaryDetector(script: [.speechStart, nil, nil, nil, .speechEnd]),
            recorder: recorder,
        )

        for _ in 0 ..< 5 {
            await session.ingest(chunkBuffer())
        }

        let finalEvents = finals(recorder.events)
        XCTAssertEqual(finalEvents.count, 1, "exactly one final on speechEnd")
        XCTAssertEqual(finalEvents.first?.text, "hallo welt")
        XCTAssertEqual(finalEvents.first?.audio.count, 4 * 4096)
    }

    /// While speech is in progress (between start and end) the running partial
    /// transcript is emitted as partials, not finals.
    func testRunningTranscriptEmittedAsPartialDuringSpeech() async {
        let manager = MockNemotronManager()
        await manager.setPartial("guten")
        let recorder = EventRecorder()
        let session = makeSession(
            manager: manager,
            detector: ScriptedBoundaryDetector(script: [.speechStart, nil, nil]),
            recorder: recorder,
        )

        for _ in 0 ..< 3 {
            await session.ingest(chunkBuffer())
        }

        XCTAssertTrue(partials(recorder.events).contains("guten"), "partial emitted while speaking")
        XCTAssertTrue(finals(recorder.events).isEmpty, "no final without a speechEnd")
    }

    func testDiscontinuityDropsPendingUtteranceAndStartsFresh() async {
        let manager = MockNemotronManager()
        await manager.setPartial("old")
        let detector = ScriptedBoundaryDetector(script: [
            .speechStart, nil, nil, nil, .speechStart, nil, nil, nil,
        ])
        let recorder = EventRecorder()
        let session = makeSession(manager: manager, detector: detector, recorder: recorder)

        for _ in 0 ..< 4 {
            await session.ingest(chunkBuffer(value: 0.1))
        }
        await manager.setStalePartialAfterReset("stale")
        await session.reset()
        let resetCount = await detector.resetCount
        XCTAssertEqual(resetCount, 1)

        for _ in 0 ..< 2 {
            await session.ingest(chunkBuffer(value: 0.7))
        }
        await manager.setPartial("fresh")
        await manager.setFinish("fresh final")
        for _ in 0 ..< 2 {
            await session.ingest(chunkBuffer(value: 0.7))
        }
        await session.flush()

        XCTAssertEqual(partials(recorder.events), ["old", "", "fresh"])
        let finalEvents = finals(recorder.events)
        XCTAssertEqual(finalEvents.map(\.text), ["fresh final"])
        XCTAssertEqual(finalEvents[0].audio.count, 16384)
        XCTAssertEqual(Set(finalEvents[0].audio), [0.7])
    }

    /// A sub-second utterance (below the 1 s minimum) is dropped as noise
    /// rather than finalized.
    func testSubSecondUtteranceDroppedAsNoise() async {
        let manager = MockNemotronManager()
        await manager.setFinish("äh")
        let recorder = EventRecorder()
        let session = makeSession(
            manager: manager,
            detector: ScriptedBoundaryDetector(script: [.speechStart, .speechEnd]),
            recorder: recorder,
        )

        for _ in 0 ..< 2 {
            await session.ingest(chunkBuffer())
        }

        // 1 chunk of speech = 4096 samples = 0.256 s < 1 s minimum → dropped.
        XCTAssertTrue(finals(recorder.events).isEmpty, "sub-second speech dropped")
    }

    /// Each utterance finalizes its own complete text via `finish()`, with no
    /// carry-over between utterances.
    func testEachUtteranceFinalizesItsOwnText() async {
        let manager = MockNemotronManager()
        let recorder = EventRecorder()
        let session = makeSession(
            manager: manager,
            detector: ScriptedBoundaryDetector(script: [
                .speechStart, nil, nil, nil, .speechEnd, // utterance 1
                .speechStart, nil, nil, nil, .speechEnd, // utterance 2
            ]),
            recorder: recorder,
        )

        await manager.setFinish("erster satz")
        for _ in 0 ..< 5 {
            await session.ingest(chunkBuffer())
        }
        await manager.setFinish("zweiter satz")
        for _ in 0 ..< 5 {
            await session.ingest(chunkBuffer())
        }

        XCTAssertEqual(finals(recorder.events).map(\.text), ["erster satz", "zweiter satz"])
    }

    /// A dropped sub-second utterance must NOT leak its text into the next
    /// utterance's final — `finish()` clears the manager's accumulation even on
    /// the drop path, so the next final carries only its own text.
    func testDroppedUtteranceDoesNotLeakIntoNextFinal() async {
        let manager = MockNemotronManager()
        let recorder = EventRecorder()
        let session = makeSession(
            manager: manager,
            detector: ScriptedBoundaryDetector(script: [
                .speechStart, .speechEnd, // utterance 1: sub-second, dropped
                .speechStart, nil, nil, nil, .speechEnd, // utterance 2
            ]),
            recorder: recorder,
        )

        await manager.setFinish("äh") // dropped as noise (1 chunk)
        for _ in 0 ..< 2 {
            await session.ingest(chunkBuffer())
        }
        await manager.setFinish("hallo welt")
        for _ in 0 ..< 5 {
            await session.ingest(chunkBuffer())
        }

        XCTAssertEqual(finals(recorder.events).map(\.text), ["hallo welt"], "dropped 'äh' must not leak")
    }

    /// `flush()` (recorder stopped mid-utterance, no `speechEnd`) commits the
    /// pending speech as a final via `finish()`.
    func testFlushCommitsPendingTailUtterance() async {
        let manager = MockNemotronManager()
        await manager.setFinish("letzter satz")
        let recorder = EventRecorder()
        let session = makeSession(
            manager: manager,
            detector: ScriptedBoundaryDetector(script: [.speechStart, nil, nil, nil]),
            recorder: recorder,
        )

        for _ in 0 ..< 4 {
            await session.ingest(chunkBuffer())
        }
        await session.flush()

        XCTAssertEqual(finals(recorder.events).map(\.text), ["letzter satz"], "tail committed on flush")
    }

    func testLongPartialSplitsWithoutFinishingManagerAndPauseCommitsOnlyRemainder() async {
        let manager = MockNemotronManager()
        let recorder = EventRecorder()
        let session = makeSession(
            manager: manager,
            detector: ScriptedBoundaryDetector(script: [.speechStart, nil, nil, nil, .speechEnd]),
            recorder: recorder,
        )
        let words = (1 ... 16).map { "word\($0)" }
        let transcript = words.joined(separator: " ")
        for _ in 0 ..< 3 {
            await session.ingest(chunkBuffer())
        }
        await manager.setPartial(transcript)
        await manager.setFinish(transcript)
        await session.ingest(chunkBuffer())

        XCTAssertEqual(finals(recorder.events).map(\.text), [words.prefix(14).joined(separator: " ")])
        XCTAssertEqual(partials(recorder.events).last, "word15 word16")
        let finishCount = await manager.finishCount
        let resetCount = await manager.resetCount
        XCTAssertEqual(finishCount, 0, "a display boundary must not flush buffered model audio")
        XCTAssertEqual(resetCount, 0)

        await session.ingest(chunkBuffer())
        XCTAssertEqual(finals(recorder.events).map(\.text).joined(separator: " "), transcript)
        XCTAssertEqual(finals(recorder.events).last?.text, "word15 word16")
        XCTAssertEqual(finals(recorder.events).map(\.audio.count), [4 * 4096, 0], "audio is assigned once across text-only boundaries")
    }

    func testRemainderOfASplitUtteranceUnderOneSecondIsKept() async {
        let manager = MockNemotronManager()
        let recorder = EventRecorder()
        let session = makeSession(
            manager: manager,
            detector: ScriptedBoundaryDetector(script: [.speechStart, nil, .speechEnd]),
            recorder: recorder,
        )
        let words = (1 ... 16).map { "word\($0)" }
        await manager.setPartial(words.joined(separator: " "))
        await manager.setFinish(words.joined(separator: " "))
        for _ in 0 ..< 3 {
            await session.ingest(chunkBuffer())
        }

        // 2 x 4096 samples of speech: under the 16000-sample noise gate.
        XCTAssertEqual(finals(recorder.events).map(\.text), [words.prefix(14).joined(separator: " "), "word15 word16"])
        XCTAssertEqual(finals(recorder.events).map(\.audio.count), [2 * 4096, 0])
    }

    func testHypothesisEqualToTheOneBeforeASplitIsShownAgain() async {
        let manager = MockNemotronManager()
        let recorder = EventRecorder()
        let session = makeSession(
            manager: manager,
            detector: ScriptedBoundaryDetector(script: [.speechStart, nil, nil]),
            recorder: recorder,
        )
        await manager.setPartial("no no")
        await session.ingest(chunkBuffer())
        await session.ingest(chunkBuffer())
        await manager.setPartial(Array(repeating: "no", count: 16).joined(separator: " "))
        await session.ingest(chunkBuffer())

        XCTAssertEqual(finals(recorder.events).count, 1)
        XCTAssertEqual(partials(recorder.events), ["no no", "no no"])
    }

    func testLongPartialThenStopDoesNotRepeatWords() async {
        let manager = MockNemotronManager()
        let recorder = EventRecorder()
        let session = makeSession(
            manager: manager,
            detector: ScriptedBoundaryDetector(script: [.speechStart, nil, nil, nil]),
            recorder: recorder,
        )
        let words = (1 ... 30).map { "word\($0)" }
        let transcript = words.joined(separator: " ")
        for _ in 0 ..< 3 {
            await session.ingest(chunkBuffer())
        }
        await manager.setPartial(transcript)
        await manager.setFinish(transcript)
        await session.ingest(chunkBuffer())
        await session.flush()

        XCTAssertEqual(finals(recorder.events).map(\.text), [
            words[0 ..< 14].joined(separator: " "),
            words[14 ..< 28].joined(separator: " "),
            "word29 word30",
        ])
    }

    func testUnchangedPartialDoesNotMistakeSlowDecoderForPause() async {
        let manager = MockNemotronManager()
        await manager.setPartial("still speaking")
        let recorder = EventRecorder()
        let session = makeSession(
            manager: manager,
            detector: ScriptedBoundaryDetector(script: [.speechStart] + Array(repeating: nil, count: 8)),
            recorder: recorder,
        )
        for _ in 0 ..< 9 {
            await session.ingest(chunkBuffer())
        }
        XCTAssertTrue(finals(recorder.events).isEmpty, "Nemotron decodes only about every 2.24 seconds; use VAD for pauses")
    }

    /// Speech that runs past the 5 s force-flush without a `speechEnd` emits a
    /// final so the overlay isn't stuck on a growing partial.
    func testForceFlushEmitsFinalAfterFiveSeconds() async {
        let manager = MockNemotronManager()
        await manager.setFinish("langer monolog")
        let recorder = EventRecorder()
        // start + 20×none = 21 chunks ≈ 5.4 s of speech → crosses forceFlushSamples.
        let script: [FluidVAD.StreamEvent.Kind?] = [.speechStart] + Array(repeating: nil, count: 20)
        let session = makeSession(
            manager: manager,
            detector: ScriptedBoundaryDetector(script: script),
            recorder: recorder,
        )

        for _ in 0 ..< 21 {
            await session.ingest(chunkBuffer())
        }

        XCTAssertFalse(finals(recorder.events).isEmpty, "force-flush emits a final past 5 s")
        XCTAssertEqual(finals(recorder.events).first?.text, "langer monolog")
    }

    func testPersistentDetectorFailureKeepsFeedingAsrAndLaterSpeechFinalizes() async {
        let manager = MockNemotronManager()
        await manager.setFinish("fresh speech")
        let detector = ScriptedBoundaryDetector(script: [.speechStart, nil, nil, nil, .speechEnd])
        await detector.setFailing(true)
        let recorder = EventRecorder()
        let session = makeSession(manager: manager, detector: detector, recorder: recorder)

        for _ in 0 ..< 8 {
            await session.ingest(chunkBuffer(value: 0.1))
        }
        let failedCalls = await detector.boundaryCallCount
        let processedBeforeRecovery = await manager.processCount
        XCTAssertEqual(failedCalls, 8 * 3)
        XCTAssertEqual(processedBeforeRecovery, 8, "ASR keeps every chunk so its stream is not spliced")

        await detector.setFailing(false)
        await detector.failNextAttempt()
        for _ in 0 ..< 2 {
            await session.ingest(chunkBuffer(value: 0.7))
        }
        await detector.failNextAttempt()
        for _ in 0 ..< 3 {
            await session.ingest(chunkBuffer(value: 0.7))
        }

        let finalEvents = finals(recorder.events)
        let processedAfterRecovery = await manager.processCount
        let totalCalls = await detector.boundaryCallCount
        XCTAssertEqual(totalCalls, 8 * 3 + 5 + 2)
        XCTAssertEqual(processedAfterRecovery, 8 + 5)
        XCTAssertEqual(finalEvents.map(\.text), ["fresh speech"])
        XCTAssertEqual(finalEvents.first?.audio.count, 4 * 4096)
        XCTAssertEqual(Set(finalEvents.first?.audio ?? []), [0.7])
    }
}

// MARK: - Test doubles

/// Scriptable `UtteranceBoundaryDetecting`: returns the next scripted event per
/// chunk (nil = no boundary), so tests drive utterance segmentation
/// deterministically without the Silero model.
private actor ScriptedBoundaryDetector: UtteranceBoundaryDetecting {
    private var script: [FluidVAD.StreamEvent.Kind?]
    private(set) var resetCount = 0
    private(set) var boundaryCallCount = 0
    private var isFailing = false
    private var failNext = false

    init(script: [FluidVAD.StreamEvent.Kind?]) {
        self.script = script
    }

    func setFailing(_ value: Bool) {
        isFailing = value
    }

    func failNextAttempt() {
        failNext = true
    }

    func boundary(in _: [Float]) throws -> FluidVAD.StreamEvent.Kind? {
        boundaryCallCount += 1
        if failNext {
            failNext = false
            throw Failure.temporary
        }
        if isFailing { throw Failure.temporary }
        return script.isEmpty ? nil : script.removeFirst()
    }

    private enum Failure: Error { case temporary }

    // swiftlint:disable:next async_without_await
    func reset() async {
        resetCount += 1
    }
}

/// Mock `NemotronStreamingAsrManaging` modelling the real contract:
/// `latestTranscript()` returns the in-progress partial; `finish()` returns the
/// complete utterance text and CLEARS both (the real `finish()` clears its
/// accumulated tokens while keeping encoder state).
private actor MockNemotronManager: NemotronStreamingAsrManaging {
    private var partial = ""
    private(set) var finishCount = 0
    private(set) var resetCount = 0
    private var finishText = ""
    private var stalePartialAfterReset: String?
    private var queuedStalePartial: String?
    private(set) var processCount = 0

    func setPartial(_ text: String) {
        partial = text
    }

    func setFinish(_ text: String) {
        finishText = text
    }

    func setStalePartialAfterReset(_ text: String) {
        stalePartialAfterReset = text
    }

    // swiftlint:disable:next async_without_await
    func prepare() async {}

    func process(_: [Float]) {
        processCount += 1
    }

    func latestTranscript() -> String? {
        if let queuedStalePartial {
            self.queuedStalePartial = nil
            return queuedStalePartial
        }
        return partial.isEmpty ? nil : partial
    }

    // swiftlint:disable:next async_without_await
    func finish() async -> String {
        finishCount += 1
        let result = finishText
        partial = ""
        finishText = ""
        return result
    }

    // swiftlint:disable:next async_without_await
    func reset() async {
        resetCount += 1
        partial = ""
        finishText = ""
        queuedStalePartial = stalePartialAfterReset
        stalePartialAfterReset = nil
    }
}

/// Thread-safe sink for the session's `@Sendable` event callback.
private final class EventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [StreamingTranscriber.Event] = []

    func record(_ event: StreamingTranscriber.Event) {
        lock.lock()
        stored.append(event)
        lock.unlock()
    }

    var events: [StreamingTranscriber.Event] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}
