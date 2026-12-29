@testable import Audio
import AudioTapLib
@testable import Core
import FluidAudio
@testable import MeetingTranscriber
@testable import Pipeline
@testable import SpeechProcessing
import XCTest

/// `CohereEngine` without a model: the CoreML load and the decode are
/// replaced, so these tests pin what the engine does around them. The model
/// itself is exercised by `CohereModelTests`, which needs the real files.
@MainActor
final class CohereEngineTests: XCTestCase {
    private var loadedVariants: [CohereModelVariant] = []
    private var decodes: [(samples: Int, options: CohereEngine.DecodeOptions)] = []
    /// A folder of its own and never created, so a regression that reaches the
    /// real download path cannot fill a shared folder with gigabytes.
    private let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("cohere-engine-tests-\(UUID().uuidString)", isDirectory: true)

    private func makeEngine(result: CoherePipeline.TranscriptionResult = CohereEngineTests.result(text: "")) -> CohereEngine {
        let engine = CohereEngine(modelsRoot: root)
        engine.installModelLoadForTesting { [self] variant in loadedVariants.append(variant) }
        engine.installTranscriptionForTesting { [self] samples, options in
            decodes.append((samples.count, options))
            return result
        }
        return engine
    }

    // MARK: - Decode options

    /// Read from what the decode was called with, the arguments the engine
    /// forwards to `transcribeLong`, not from `decodeOptions` alone.
    func testDecodeUsesTheDefaultChunkingWithSilentWindowsSkipped() async throws {
        let engine = makeEngine()

        _ = try await engine.transcribeSegments(audioPath: writeWAV(seconds: 1, rate: 16000))

        let options = try XCTUnwrap(decodes.first?.options)
        XCTAssertEqual(options.chunking, .automatic, "pause-aligned chunks dropped whole German sentences")
        XCTAssertTrue(options.skipSilentWindows, "silence must not reach a decoder without anti-loop filters")
    }

    func testANamedLanguageReachesTheDecodeAndNoneMeansDetection() async throws {
        let engine = makeEngine()
        let audio = try writeWAV(seconds: 1, rate: 16000)

        engine.language = "nl"
        _ = try await engine.transcribeSegments(audioPath: audio)
        engine.language = nil
        _ = try await engine.transcribeSegments(audioPath: audio)

        XCTAssertEqual(decodes.map(\.options.language), [.dutch, nil])
    }

    // MARK: - Segments

    func testTheResultIsGroupedIntoTimedSegments() async throws {
        let engine = makeEngine(result: Self.result(
            text: "Hallo zusammen. Wie geht es?",
            words: [("Hallo", 0.1, 0.4), ("zusammen.", 0.4, 0.9), ("Wie", 1.2, 1.4), ("geht", 1.4, 1.6), ("es?", 1.6, 1.9)],
        ))

        let segments = try await engine.transcribeSegments(audioPath: writeWAV(seconds: 2, rate: 16000))

        XCTAssertEqual(segments.map(\.text), ["Hallo zusammen.", "Wie geht es?"])
        XCTAssertEqual(segments.map(\.start), [0.1, 1.2])
    }

    /// Without word times (`wordTimings` nil, as when the heads are missing) the text is kept and spread over the audio's own
    /// duration, read from the file the engine decoded.
    func testMissingWordTimesKeepTheTextSpreadOverTheAudio() async throws {
        let engine = makeEngine(result: Self.result(text: "Eins. Zwei.", words: nil, alignmentError: "window 0: too few frames"))

        let segments = try await engine.transcribeSegments(audioPath: writeWAV(seconds: 3, rate: 16000))

        XCTAssertEqual(segments.map(\.text), ["Eins.", "Zwei."])
        XCTAssertEqual(segments.last?.end ?? 0, 3, accuracy: 0.01)
    }

    /// Without word times the segment times are an estimate, and say so, so
    /// the mute filter downstream keeps the text: a 90 s microphone track
    /// muted for its first 70 s with one sentence from the last 20 s.
    func testEstimatedSegmentsSurviveTheMuteFilter() async throws {
        let engine = makeEngine(result: Self.result(text: "Spoken after the mute.", words: nil))

        let segments = try await engine.transcribeSegments(audioPath: writeWAV(seconds: 90, rate: 16000))

        XCTAssertEqual(segments.map(\.timesEstimated), [true])
        XCTAssertEqual(segments.removingMuted([MicMuteInterval(start: 0, end: 70)]).map(\.text), ["Spoken after the mute."])
    }

    /// The named language reaches the grouping: Japanese text in Latin
    /// letters is still read as written without spaces, so the digit pieces
    /// of "2026" keep their times and the segment ends with the last one.
    func testTheNamedLanguageReachesTheGrouping() async throws {
        let engine = makeEngine(result: Self.result(
            text: "AI Meetup 2026",
            words: [("AI", 0, 0.2), ("Meetup", 0.3, 0.6), ("20", 0.7, 0.8), ("26", 0.8, 0.9)],
        ))
        engine.language = "ja"

        let segments = try await engine.transcribeSegments(audioPath: writeWAV(seconds: 2, rate: 16000))

        XCTAssertEqual(segments.map(\.end), [0.9])
    }

    func testAnEmptyResultGivesNoSegments() async throws {
        let engine = makeEngine()

        let segments = try await engine.transcribeSegments(audioPath: writeWAV(seconds: 1, rate: 16000))

        XCTAssertTrue(segments.isEmpty)
    }

    // MARK: - Audio

    func testAudioAtAnotherRateIsResampledTo16kHz() async throws {
        let engine = makeEngine()

        _ = try await engine.transcribeSegments(audioPath: writeWAV(seconds: 2, rate: 48000))

        XCTAssertEqual(Double(decodes.first?.samples ?? 0), 32000, accuracy: 16)
    }

    func testAnUnreadableFileIsTheFilesFault() async {
        let engine = makeEngine()
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("no-such-\(UUID()).wav")

        do {
            _ = try await engine.transcribeSegments(audioPath: missing)
            XCTFail("expected a throw")
        } catch {
            XCTAssertEqual(TranscriptionFailureScope.of(error), .file, "\(error)")
            XCTAssertTrue(
                error.localizedDescription.hasPrefix("Cohere Transcribe could not read the audio: "), error.localizedDescription,
            )
        }
    }

    /// One 10 ms hop is the shortest input with a mel frame; one sample less
    /// has none, and `CoherePipeline` would throw for it.
    func testMinimumAudioIsOneMelHop() {
        let engine = CohereEngine(modelsRoot: root)
        let mel = CohereMelSpectrogram()

        XCTAssertEqual(mel.compute(audio: [Float](repeating: 0, count: engine.minimumAudioFrames - 1)).validFrames, 0)
        XCTAssertGreaterThan(mel.compute(audio: [Float](repeating: 0, count: engine.minimumAudioFrames)).validFrames, 0)
    }

    // MARK: - Model lifecycle

    func testAFailedLoadFailsTheJobWithItsReason() async {
        let engine = CohereEngine(modelsRoot: root)
        engine.installModelLoadForTesting { _ in throw CohereAsrError.modelNotFound("decoder missing") }

        let ended = await outcome { _ = try await engine.transcribeSegments(audioPath: self.writeWAV(seconds: 1, rate: 16000)) }

        let reason = CohereLoadFailureReason.describe(CohereAsrError.modelNotFound("decoder missing"))
        XCTAssertEqual(ended, "failed with \(CohereEngineError.modelNotLoaded(reason: reason))")
        XCTAssertEqual(engine.modelState, .unloaded)
        XCTAssertEqual(TranscriptionFailureScope.of(CohereEngineError.modelNotLoaded(reason: nil)), .engine)
    }

    func testChangingTheVariantReleasesTheModelAndTheNextLoadUsesIt() async {
        let engine = makeEngine()
        await engine.loadModel()
        XCTAssertEqual(engine.modelState, .loaded)

        engine.applyVariant(.full)
        XCTAssertEqual(engine.modelState, .unloaded)
        await engine.loadModel()

        XCTAssertEqual(loadedVariants, [.nano, .full])
        XCTAssertEqual(engine.modelState, .loaded)
    }

    func testSettingTheSameVariantKeepsTheModel() async {
        let engine = makeEngine()
        await engine.loadModel()

        engine.applyVariant(.nano)

        XCTAssertEqual(engine.modelState, .loaded)
    }

    func testAReleaseDuringALoadLeavesNoModel() async {
        let gate = MainActorGate()
        let engine = CohereEngine(modelsRoot: root)
        engine.installModelLoadForTesting { _ in await gate.wait() }
        let load = Task { @MainActor in await engine.loadModel() }
        await waitFor(gate.hasWaiter, timeout: regressionCeiling)

        engine.releaseModel()
        gate.open()
        await load.value

        XCTAssertEqual(engine.modelState, .unloaded)
    }

    func testACancelledJobDoesNotWaitForTheLoadButTheLoadRunsOn() async {
        let gate = MainActorGate()
        var loads = 0
        let engine = CohereEngine(modelsRoot: root)
        engine.installModelLoadForTesting { _ in
            loads += 1
            await gate.wait()
        }
        let job = Task { @MainActor in
            await outcome { _ = try await engine.transcribeSegments(audioPath: URL(fileURLWithPath: "/dev/null")) }
        }
        await waitFor(gate.hasWaiter, timeout: regressionCeiling)
        job.cancel()

        let jobOutcome = await value(of: job)
        XCTAssertEqual(jobOutcome, "cancelled")

        let next = Task { @MainActor in
            gate.open()
            await engine.loadModel()
            return true
        }
        _ = await value(of: next)
        XCTAssertEqual(loads, 1, "the next caller loaded again instead of joining the load")
        XCTAssertEqual(engine.modelState, .loaded)
    }

    /// Picking another variant while a job waits for its load releases that
    /// load; the job then loads the variant now picked instead of failing.
    func testAVariantChangeDuringAJobsLoadLoadsTheNewVariant() async throws {
        let gate = MainActorGate()
        var loads: [CohereModelVariant] = []
        let engine = CohereEngine(modelsRoot: root)
        engine.installModelLoadForTesting { variant in
            loads.append(variant)
            if variant == .nano { await gate.wait() }
        }
        engine.installTranscriptionForTesting { _, _ in Self.result(text: "") }
        let audio = try writeWAV(seconds: 1, rate: 16000)
        let job = Task { @MainActor in
            await outcome { _ = try await engine.transcribeSegments(audioPath: audio) }
        }
        await waitFor(gate.hasWaiter, timeout: regressionCeiling)

        engine.applyVariant(.full)
        gate.open()

        let jobOutcome = await value(of: job)
        XCTAssertEqual(jobOutcome, "returned")
        XCTAssertEqual(loads, [.nano, .full])
        XCTAssertEqual(engine.modelState, .loaded)
    }

    /// A load released by a variant change does not leave its failure under
    /// the variant picked since.
    func testAFailureOfAReleasedLoadIsNotReported() async {
        let gate = MainActorGate()
        let engine = CohereEngine(modelsRoot: root)
        engine.installModelLoadForTesting { _ in
            await gate.wait()
            throw CocoaError(.fileReadNoSuchFile)
        }
        let load = Task { @MainActor in await engine.loadModel() }
        await waitFor(gate.hasWaiter, timeout: regressionCeiling)

        engine.applyVariant(.full)
        gate.open()
        await load.value

        XCTAssertNil(engine.loadFailureReason)
    }

    /// FluidAudio's load errors carry the model folder, which holds the
    /// account name; the reason goes into notifications and the automation
    /// API, so it is worded without the path.
    func testALoadFailureReasonCarriesNoLocalPath() async {
        let engine = CohereEngine(modelsRoot: root)
        let path = "/Users/alice/Library/Application Support/FluidAudio/Models/cohere-transcribe-2.0-nano/q8"
        engine.installModelLoadForTesting { _ in
            throw CohereAsrError.modelNotFound("Decoder at \(path)/cohere_decoder_cache_external_v4.mlmodelc has 8 layers")
        }

        let ended = await outcome { _ = try await engine.transcribeSegments(audioPath: self.writeWAV(seconds: 1, rate: 16000)) }

        let reason = engine.loadFailureReason ?? ""
        XCTAssertFalse(reason.isEmpty)
        XCTAssertFalse(reason.contains("/Users"), reason)
        XCTAssertFalse(ended.contains("/Users"), ended)
        XCTAssertFalse(CohereLoadFailureReason.describe(CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: path])).contains("/Users"))
    }

    // MARK: - Variant changes during a job

    /// Nano, then Full, then Nano again while the job's Nano load runs: the
    /// variant is back where it was, but the load the job waited for was
    /// released, so the job loads again rather than failing.
    func testAVariantChangedAndChangedBackDuringALoadStillLoads() async throws {
        let gate = MainActorGate()
        var loads: [CohereModelVariant] = []
        let engine = CohereEngine(modelsRoot: root)
        engine.installModelLoadForTesting { variant in
            loads.append(variant)
            if loads.count == 1 { await gate.wait() }
        }
        engine.installTranscriptionForTesting { _, _ in Self.result(text: "") }
        let audio = try writeWAV(seconds: 1, rate: 16000)
        let job = Task { @MainActor in
            await outcome { _ = try await engine.transcribeSegments(audioPath: audio) }
        }
        await waitFor(gate.hasWaiter, timeout: regressionCeiling)

        engine.applyVariant(.full)
        engine.applyVariant(.nano)
        gate.open()

        let jobOutcome = await value(of: job)
        XCTAssertEqual(jobOutcome, "returned")
        XCTAssertEqual(loads, [.nano, .nano])
        XCTAssertEqual(engine.modelState, .loaded)
    }

    /// A variant picked while the job reads its audio releases the model the
    /// job loaded; the decode then needs the new one and loads it first.
    func testAVariantChangeWhileTheAudioIsReadLoadsTheNewVariantBeforeTheDecode() async {
        let gate = MainActorGate()
        var loads: [CohereModelVariant] = []
        let engine = CohereEngine(modelsRoot: root)
        engine.installModelLoadForTesting { variant in loads.append(variant) }
        engine.installSampleLoadForTesting { _ in
            await gate.wait()
            return [Float](repeating: 0.01, count: 16000)
        }
        engine.installTranscriptionForTesting { _, _ in Self.result(text: "") }
        let job = Task { @MainActor in
            await outcome { _ = try await engine.transcribeSegments(audioPath: URL(fileURLWithPath: "/dev/null")) }
        }
        await waitFor(gate.hasWaiter, timeout: regressionCeiling)
        XCTAssertEqual(loads, [.nano])

        engine.applyVariant(.full)
        gate.open()

        let jobOutcome = await value(of: job)
        XCTAssertEqual(jobOutcome, "returned")
        XCTAssertEqual(loads, [.nano, .full])
        XCTAssertEqual(engine.modelState, .loaded)
    }

    /// A load that fails on its own, with no variant change, fails the job
    /// once rather than being retried.
    func testAFailedLoadIsNotRetried() async {
        var loads = 0
        let engine = CohereEngine(modelsRoot: root)
        engine.installModelLoadForTesting { _ in
            loads += 1
            throw CohereAsrError.modelNotFound("x")
        }

        _ = await outcome { _ = try await engine.transcribeSegments(audioPath: self.writeWAV(seconds: 1, rate: 16000)) }

        XCTAssertEqual(loads, 1)
    }

    // MARK: - Download

    func testALoadDownloadsMissingFilesFirst() async {
        var downloads = 0
        let engine = makeEngine()
        engine.installModelDownloadForTesting(onDisk: false) { report in
            downloads += 1
            report(0.5)
        }

        await engine.loadModel()

        XCTAssertEqual(downloads, 1)
        XCTAssertEqual(engine.modelState, .loaded)
    }

    /// A download progress report that arrives once the files are fetched and
    /// the CoreML load runs does not turn the status back to downloading.
    func testALateDownloadReportDoesNotTurnALoadBackToDownloading() async {
        let gate = MainActorGate()
        var lateReport: (@MainActor (Double) -> Void)?
        let engine = CohereEngine(modelsRoot: root)
        engine.installModelLoadForTesting { _ in await gate.wait() }
        engine.installModelDownloadForTesting(onDisk: false) { report in lateReport = report }
        let load = Task { @MainActor in await engine.loadModel() }
        await waitFor(gate.hasWaiter, timeout: regressionCeiling)
        XCTAssertEqual(engine.modelState, .loading)

        lateReport?(0.4)

        XCTAssertEqual(engine.modelState, .loading)
        gate.open()
        await load.value
        XCTAssertEqual(engine.modelState, .loaded)
    }

    func testFilesOnDiskAreNotDownloadedAgain() async {
        var downloads = 0
        let engine = makeEngine()
        engine.installModelDownloadForTesting(onDisk: true) { _ in downloads += 1 }

        await engine.loadModel()
        XCTAssertEqual(downloads, 0, "load")

        // A fresh engine, so the launch download's own on-disk check decides,
        // not the loaded model.
        let launch = makeEngine()
        launch.installModelDownloadForTesting(onDisk: true) { _ in downloads += 1 }
        await launch.downloadModelIfMissing()
        XCTAssertEqual(downloads, 0, "launch download")
    }

    func testALaunchDownloadLeavesTheEngineUnloaded() async {
        let engine = makeEngine()
        var sawDownloading = false
        engine.installModelDownloadForTesting(onDisk: false) { _ in sawDownloading = engine.modelState == .downloading }

        await engine.downloadModelIfMissing()

        XCTAssertTrue(sawDownloading)
        XCTAssertEqual(engine.modelState, .unloaded)
        XCTAssertTrue(loadedVariants.isEmpty, "a launch download must not load the model")
    }

    func testAJobDuringTheLaunchDownloadJoinsItInsteadOfDownloadingTwice() async {
        let gate = MainActorGate()
        var downloads = 0
        var onDisk = false
        let engine = makeEngine()
        engine.installModelDownloadForTesting(onDisk: false) { _ in
            downloads += 1
            await gate.wait()
            onDisk = true
        }
        let launch = Task { @MainActor in await engine.downloadModelIfMissing() }
        await waitFor(gate.hasWaiter, timeout: regressionCeiling)
        let job = Task { @MainActor in
            engine.installModelDownloadForTesting(onDisk: true) { _ in downloads += 1 }
            // Opened from inside, so the job joins the download before it can end.
            gate.open()
            await engine.loadModel()
        }
        await launch.value
        await job.value

        XCTAssertTrue(onDisk)
        XCTAssertEqual(downloads, 1)
        XCTAssertEqual(engine.modelState, .loaded)
    }

    /// A launch download of Full, then Nano picked: the progress belongs to
    /// Full, so the engine, now on Nano, does not show it.
    func testALaunchDownloadsProgressIsNotShownForAnotherVariant() async {
        let gate = MainActorGate()
        let engine = makeEngine()
        engine.applyVariant(.full)
        engine.installModelDownloadForTesting(onDisk: false) { report in
            report(0.3)
            await gate.wait()
            report(0.7)
        }
        let launch = Task { @MainActor in await engine.downloadModelIfMissing() }
        await waitFor(gate.hasWaiter, timeout: regressionCeiling)
        XCTAssertEqual(engine.modelState, .downloading)

        engine.applyVariant(.nano)
        XCTAssertEqual(engine.modelState, .unloaded)
        XCTAssertEqual(engine.downloadProgress, 0)
        gate.open()
        await launch.value

        XCTAssertEqual(engine.modelState, .unloaded)
        XCTAssertEqual(engine.downloadProgress, 0)
    }

    /// The pipeline reads the count after each file, so one file's must not
    /// stay for the next.
    func testTheEngineReportsHowManyPassagesTheLastFileLost() async throws {
        let engine = makeEngine()
        let audio = try writeWAV(seconds: 1, rate: 16000)

        engine.installTranscriptionForTesting { _, _ in Self.result(text: "Hello.", cappedWindows: 2) }
        _ = try await engine.transcribeSegments(audioPath: audio)
        XCTAssertEqual(engine.truncatedPassages, 2)

        engine.installTranscriptionForTesting { _, _ in Self.result(text: "Hello.") }
        _ = try await engine.transcribeSegments(audioPath: audio)
        XCTAssertEqual(engine.truncatedPassages, 0)
    }

    /// A release without a variant change keeps the launch download's status.
    func testAReleaseDuringALaunchDownloadKeepsItsProgress() async {
        let gate = MainActorGate()
        let engine = makeEngine()
        engine.installModelDownloadForTesting(onDisk: false) { report in
            report(0.3)
            await gate.wait()
        }
        let launch = Task { @MainActor in await engine.downloadModelIfMissing() }
        await waitFor(gate.hasWaiter, timeout: regressionCeiling)

        engine.releaseModel()

        XCTAssertEqual(engine.modelState, .downloading)
        XCTAssertEqual(engine.downloadProgress, 0.3)
        gate.open()
        await launch.value
    }

    func testTheModelFolderIsTheVariantsRepositoryUnderTheRoot() {
        let root = URL(fileURLWithPath: "/models")
        let engine = CohereEngine(modelsRoot: root)

        XCTAssertEqual(engine.modelDirectory(.nano).path, "/models/cohere-transcribe-2.0-nano/q8")
        XCTAssertEqual(engine.modelDirectory(.full).path, "/models/cohere-transcribe-2.0/f16")
    }

    func testTheDefaultRootIsFluidAudiosModelsFolder() {
        XCTAssertEqual(
            CohereEngine().modelDirectory(.nano),
            MLModelConfigurationUtils.defaultModelsDirectory(for: .cohereTranscribe2NanoCoreml),
        )
    }

    // MARK: - Helpers

    private static func result(
        text: String,
        // swiftlint:disable:next discouraged_optional_collection
        words: [(String, Double, Double)]? = [],
        alignmentError: String? = nil,
        cappedWindows: Int = 0,
    ) -> CoherePipeline.TranscriptionResult {
        CoherePipeline.TranscriptionResult(
            text: text, tokenIds: [], encoderSeconds: 0, decoderSeconds: 0, totalSeconds: 0, cappedWindows: cappedWindows,
            wordTimings: words.map { $0.map { WordTiming(word: $0.0, startTime: $0.1, endTime: $0.2) } },
            alignmentError: alignmentError,
        )
    }

    private func writeWAV(seconds: Double, rate: Int) throws -> URL {
        let dir = try makeTempDirectory(prefix: "cohere_engine")
        let url = dir.appendingPathComponent("audio.wav")
        let samples = [Float](repeating: 0.01, count: Int(seconds * Double(rate)))
        try AudioMixer.saveWAV(samples: samples, sampleRate: rate, url: url)
        return url
    }
}
