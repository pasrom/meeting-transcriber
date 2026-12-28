import FluidAudio
@testable import MeetingTranscriber
@testable import SpeechProcessing
import XCTest

/// Which vocabulary Parakeet rescores a track with when the choice changes, a
/// job is cancelled, a file goes missing or captions run in between. The CTC
/// models are replaced by boosters that note the terms they were made from.
@MainActor
final class ParakeetVocabularyPerJobTests: XCTestCase {
    private var prepared: [[String]] = []
    private var rescored: [[String]] = []
    /// Parks each preparation until it is opened; nil lets them through.
    private var gate: MainActorGate?
    /// Stands for a download on a connection that stays open and silent.
    private var hangsUntilCancelled = false
    /// Core ML finishes loading a model whether or not its task was cancelled.
    private var ignoresCancellation = false
    private weak var lastModels: ModelsStandIn?

    func testTheNextJobIsRescoredWithItsOwnVocabulary() async throws {
        let engine = makeEngine()
        let first = try choices("Northstar")
        let second = try choices("Mikael")

        try await transcribe(engine, first)
        // Settings reach the engine during the first job; its second track must not see them.
        engine.customVocabularyPath = second.customVocabularyPath
        try await transcribe(engine, first)
        try await transcribe(engine, engine.transcriptionChoices)

        XCTAssertEqual(rescored, [["Northstar"], ["Northstar"], ["Mikael"]])
        XCTAssertEqual(prepared, [["Northstar"], ["Mikael"]])
    }

    func testAJobWithoutVocabularyIsNotRescoredWithTheOneBefore() async throws {
        let engine = makeEngine()

        try await transcribe(engine, choices("Northstar"))
        try await transcribe(engine, TranscriptionChoices())

        XCTAssertEqual(rescored, [["Northstar"]])
    }

    func testACancelledJobEndsAPreparationThatHangs() async throws {
        let engine = makeEngine()
        let choices = try choices("Northstar")
        hangsUntilCancelled = true
        let job = Task { @MainActor in await outcome { try await self.transcribe(engine, choices) } }
        await waitFor(!prepared.isEmpty, timeout: regressionCeiling)
        job.cancel()
        let jobOutcome = await value(of: job)
        XCTAssertEqual(jobOutcome, "cancelled")
        hangsUntilCancelled = false

        let nextJob = Task { @MainActor in await outcome { try await self.transcribe(engine, choices) } }
        let nextOutcome = await value(of: nextJob)

        XCTAssertEqual(nextOutcome, "returned", "the next job waits for a download that never ends")
        XCTAssertEqual(rescored, [["Northstar"]])
        XCTAssertEqual(prepared, [["Northstar"], ["Northstar"]])
    }

    func testAPreparationGoesOnWhileAnotherJobWaitsForIt() async throws {
        let engine = makeEngine()
        let choices = try choices("Northstar")
        let gate = MainActorGate()
        self.gate = gate
        let job = Task { @MainActor in await outcome { try await self.transcribe(engine, choices) } }
        await waitFor(gate.hasWaiter, timeout: regressionCeiling)
        // The second job reaches its wait without giving up the main actor in
        // between, so whoever sees the flag knows that it waits.
        var secondAsked = false
        let second = Task { @MainActor in
            secondAsked = true
            return await outcome { try await self.transcribe(engine, choices) }
        }
        await waitFor(secondAsked, timeout: regressionCeiling)

        job.cancel()
        let jobOutcome = await value(of: job)
        gate.open()
        let secondOutcome = await value(of: second)

        XCTAssertEqual(jobOutcome, "cancelled")
        XCTAssertEqual(secondOutcome, "returned")
        XCTAssertEqual(rescored, [["Northstar"]])
        XCTAssertEqual(prepared, [["Northstar"]])
    }

    func testTheNextPreparationStartsOnlyAfterTheCancelledOneHasEnded() async throws {
        let engine = makeEngine()
        let choices = try choices("Northstar")
        await cancelJobDuringPreparation(engine, choices)

        await assertWaitsForTheCancelledPreparation(engine, choices, rescoredWith: "Northstar")
    }

    func testItWaitsAlsoAfterARelease() async throws {
        let engine = makeEngine()
        let choices = try choices("Northstar")
        await cancelJobDuringPreparation(engine, choices)

        engine.releaseModel() // the queue is empty, so an idle release follows

        await assertWaitsForTheCancelledPreparation(engine, choices, rescoredWith: "Northstar")
    }

    func testItWaitsAlsoWithAnotherVocabulary() async throws {
        let engine = makeEngine()
        try await cancelJobDuringPreparation(engine, choices("Northstar"))

        try await assertWaitsForTheCancelledPreparation(engine, choices("Mikael"), rescoredWith: "Mikael")
    }

    func testAJobWithoutVocabularyDoesNotWaitButTheOneAfterItDoes() async throws {
        let engine = makeEngine()
        let choices = try choices("Northstar")
        await cancelJobDuringPreparation(engine, choices)

        let without = Task { @MainActor in await outcome { try await self.transcribe(engine, TranscriptionChoices()) } }
        let withoutOutcome = await value(of: without)
        XCTAssertEqual(withoutOutcome, "returned")
        XCTAssertEqual(rescored, [])

        await assertWaitsForTheCancelledPreparation(engine, choices, rescoredWith: "Northstar")
    }

    func testACancelledPreparationThatFinishesAnywayStaysOutOfMemory() async throws {
        let engine = makeEngine()
        ignoresCancellation = true
        try await cancelJobDuringPreparation(engine, choices("Northstar"))
        XCTAssertNotNil(lastModels)

        gate?.open()
        await waitFor(lastModels == nil, timeout: regressionCeiling)

        XCTAssertNil(lastModels, "nobody wants the vocabulary, yet it is kept")
    }

    func testAReleaseDropsAFinishedVocabulary() async throws {
        let engine = makeEngine()
        try await transcribe(engine, choices("Northstar"))
        XCTAssertNotNil(lastModels)

        engine.releaseModel()
        await waitFor(lastModels == nil, timeout: regressionCeiling)

        XCTAssertNil(lastModels)
    }

    func testACancelledJobKeepsAFinishedVocabularyForTheNextOne() async throws {
        let engine = makeEngine()
        let choices = try choices("Northstar")
        try await transcribe(engine, choices)

        let job = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return await outcome { try await self.transcribe(engine, choices) }
        }
        _ = await value(of: job)
        try await transcribe(engine, choices)

        XCTAssertEqual(prepared, [["Northstar"]])
    }

    func testAnUnreadableFileGivesATranscriptWithoutVocabulary() async throws {
        let engine = makeEngine()
        let missing = try makeTempDirectory(prefix: "vocabulary").appendingPathComponent("terms.txt")

        try await transcribe(engine, choices("Northstar"))
        try await transcribe(engine, TranscriptionChoices(customVocabularyPath: missing.path))
        XCTAssertEqual(rescored, [["Northstar"]])

        try "Mikael\n".write(to: missing, atomically: true, encoding: .utf8)
        try await transcribe(engine, TranscriptionChoices(customVocabularyPath: missing.path))
        XCTAssertEqual(rescored, [["Northstar"], ["Mikael"]])
    }

    func testCaptionsBetweenTwoTracksLeaveTheVocabularyAlone() async throws {
        let engine = makeEngine()
        let choices = try choices("Northstar")
        let other = try self.choices("Mikael")

        try await transcribe(engine, choices)
        engine.customVocabularyPath = other.customVocabularyPath
        _ = try await engine.transcribeSamples([0])
        try await transcribe(engine, choices)

        XCTAssertEqual(rescored, [["Northstar"], ["Northstar"]])
        XCTAssertEqual(prepared, [["Northstar"]])
    }

    func testAReleaseDuringADecodeTakesNoVocabularyFromIt() async throws {
        let engine = makeEngine { $0.releaseModel() }

        try await transcribe(engine, choices("Northstar"))

        XCTAssertEqual(rescored, [["Northstar"]])
    }

    // MARK: - Helpers

    /// What a booster holds in memory.
    private final class ModelsStandIn: Sendable {}

    /// Leaves the preparation parked and its job gone.
    private func cancelJobDuringPreparation(_ engine: ParakeetEngine, _ choices: TranscriptionChoices) async {
        let gate = MainActorGate()
        self.gate = gate
        let job = Task { @MainActor in await outcome { try await self.transcribe(engine, choices) } }
        await waitFor(gate.hasWaiter, timeout: regressionCeiling)
        job.cancel()
        let jobOutcome = await value(of: job)
        XCTAssertEqual(jobOutcome, "cancelled", "the cancelled job waited for the vocabulary")
    }

    /// The next job must not load into the folder the cancelled preparation
    /// still writes to, and must not use what comes of it.
    private func assertWaitsForTheCancelledPreparation(
        _ engine: ParakeetEngine, _ choices: TranscriptionChoices, rescoredWith term: String,
        file: StaticString = #filePath, line: UInt = #line,
    ) async {
        let job = Task { @MainActor in await outcome { try await self.transcribe(engine, choices) } }
        // Runs out in a correct run: nothing may start before the gate opens.
        await waitFor(prepared.count > 1, timeout: .milliseconds(300))
        XCTAssertEqual(prepared, [["Northstar"]], "two preparations at a time", file: file, line: line)
        gate?.open()
        let jobOutcome = await value(of: job)

        XCTAssertEqual(jobOutcome, "returned", file: file, line: line)
        XCTAssertEqual(rescored, [[term]], file: file, line: line)
        XCTAssertEqual(prepared, [["Northstar"], [term]], file: file, line: line)
    }

    private func makeEngine(duringDecode: @escaping @MainActor (ParakeetEngine) -> Void = { _ in }) -> ParakeetEngine {
        let engine = ParakeetEngine()
        engine.installVocabularyBoosterForTesting { [self] terms in
            prepared.append(terms)
            let models = ModelsStandIn()
            lastModels = models
            await gate?.wait()
            if hangsUntilCancelled { try await Task.sleep(for: .seconds(3600)) }
            if !ignoresCancellation { try Task.checkCancellation() }
            return ParakeetVocabularyBooster { [self] _, _, _ in
                withExtendedLifetime(models) { rescored.append(terms) }
                return nil
            }
        }
        engine.installTranscriptionForTesting(
            file: { [weak engine] _, _ in
                if let engine { duringDecode(engine) }
                return ASRResult(
                    text: "text", confidence: 1, duration: 1, processingTime: 0.01,
                    tokenTimings: [TokenTiming(token: " text", tokenId: 0, startTime: 0, endTime: 1, confidence: 1)],
                )
            },
            samples: { _ in ASRResult(text: "", confidence: 1, duration: 1, processingTime: 0.01) },
        )
        return engine
    }

    private func transcribe(_ engine: ParakeetEngine, _ choices: TranscriptionChoices) async throws {
        let segments = try await engine.transcribeSegments(audioPath: URL(fileURLWithPath: "/tmp/input.wav"), choices: choices)
        XCTAssertEqual(segments.map(\.text), ["text"])
    }

    private func choices(_ term: String) throws -> TranscriptionChoices {
        let url = try makeTempDirectory(prefix: "vocabulary").appendingPathComponent("terms.txt")
        try "\(term)\n".write(to: url, atomically: true, encoding: .utf8)
        return TranscriptionChoices(customVocabularyPath: url.path)
    }
}
