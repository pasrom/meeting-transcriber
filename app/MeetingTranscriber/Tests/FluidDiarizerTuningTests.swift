@testable import Core
import CoreML
import FluidAudio
@testable import MeetingTranscriber
@testable import SpeechProcessing
import XCTest

/// Tests the `OfflineDiarizerTuning` struct and its `OfflineDiarizerConfig`
/// projection. These verify the defaults track FluidAudio's `community`
/// configs except where the app departs from them on purpose (minimum
/// segment duration, `warmStartFa`, segmentation step ratio), and that the pure builder
/// applies tuning without disturbing other knobs.
final class FluidDiarizerTuningTests: XCTestCase {
    // MARK: - Defaults

    func testTuningStructDefaults() {
        let tuning = OfflineDiarizerTuning.defaults

        // Mirror FluidAudio's Clustering.community + Embedding.community,
        // except the minimum segment duration (0 keeps speaker turns of any
        // length) and warmStartFa (0.1 there since 0.18.8).
        XCTAssertEqual(tuning.clusterThreshold, OfflineDiarizerConfig.Clustering.community.threshold)
        XCTAssertEqual(tuning.warmStartFa, 0.07)
        XCTAssertEqual(tuning.warmStartFb, OfflineDiarizerConfig.Clustering.community.warmStartFb)
        XCTAssertEqual(tuning.minSegmentDurationSeconds, 0.0)
        XCTAssertEqual(tuning.excludeOverlap, OfflineDiarizerConfig.Embedding.community.excludeOverlap)
    }

    /// The default tuning reaches FluidAudio as a 0 s minimum, which its
    /// config validation accepts.
    func testDefaultTuningPassesAZeroMinimumSegmentToFluidAudio() throws {
        let config = FluidOfflineProcessor.makeConfig(tuning: .defaults, speakers: .auto)
        XCTAssertEqual(config.embedding.minSegmentDurationSeconds, 0.0)
        XCTAssertNoThrow(try config.validate())
    }

    // MARK: - apply(to:)

    func testTuningAppliedToOfflineConfig() {
        let tuning = OfflineDiarizerTuning(
            clusterThreshold: 0.5,
            warmStartFa: 0.12,
            warmStartFb: 1.1,
            minSegmentDurationSeconds: 2.0,
            excludeOverlap: false,
        )

        let config = tuning.apply(to: OfflineDiarizerConfig())

        XCTAssertEqual(config.clustering.threshold, 0.5)
        XCTAssertEqual(config.clustering.warmStartFa, 0.12)
        XCTAssertEqual(config.clustering.warmStartFb, 1.1)
        XCTAssertEqual(config.embedding.minSegmentDurationSeconds, 2.0)
        XCTAssertFalse(config.embedding.excludeOverlap)
    }

    func testTuningPreservesUnrelatedKnobs() {
        let tuning = OfflineDiarizerTuning(
            clusterThreshold: 0.42,
            warmStartFa: 0.05,
            warmStartFb: 0.5,
            minSegmentDurationSeconds: 0.5,
            excludeOverlap: true,
        )

        let config = tuning.apply(to: OfflineDiarizerConfig())

        // Segmentation, VBx and post-processing knobs must come from defaults.
        XCTAssertEqual(
            config.segmentation.windowDurationSeconds,
            OfflineDiarizerConfig.Segmentation.community.windowDurationSeconds,
        )
        XCTAssertEqual(config.vbx.maxIterations, OfflineDiarizerConfig.VBx.community.maxIterations)
        XCTAssertEqual(
            config.postProcessing.minGapDurationSeconds,
            OfflineDiarizerConfig.PostProcessing.community.minGapDurationSeconds,
        )
    }

    // MARK: - FluidOfflineProcessor.makeConfig

    func testMakeConfigAppliesTuning() {
        let tuning = OfflineDiarizerTuning(
            clusterThreshold: 0.55,
            warmStartFa: 0.08,
            warmStartFb: 0.9,
            minSegmentDurationSeconds: 1.5,
            excludeOverlap: false,
        )
        let config = FluidOfflineProcessor.makeConfig(tuning: tuning, speakers: .auto)

        XCTAssertEqual(config.clustering.threshold, 0.55)
        XCTAssertEqual(config.clustering.warmStartFa, 0.08)
        XCTAssertEqual(config.clustering.warmStartFb, 0.9)
        XCTAssertEqual(config.embedding.minSegmentDurationSeconds, 1.5)
        XCTAssertFalse(config.embedding.excludeOverlap)
        XCTAssertNil(config.clustering.minSpeakers)
        XCTAssertNil(config.clustering.maxSpeakers)
    }

    /// The segmentation window advances by a tenth of its length, not
    /// FluidAudio's fifth, on every speaker-range branch. The literal is
    /// deliberate: a test against the app's own constant would stay green if
    /// the constant reverted.
    func testMakeConfigUsesAStepRatioOfOneTenth() {
        let ranges: [SpeakerCountRange] = [.auto, .exactly(4), SpeakerCountRange(min: 2, max: 6)]
        for range in ranges {
            let config = FluidOfflineProcessor.makeConfig(tuning: .defaults, speakers: range)
            XCTAssertEqual(config.segmentation.stepRatio, 0.1, "speakers \(range)")
        }
    }

    func testMakeConfigForcesExactSpeakerCount() {
        // Equal bounds force an exact count, see makeConfig.
        let config = FluidOfflineProcessor.makeConfig(tuning: .defaults, speakers: .exactly(4))

        XCTAssertEqual(config.clustering.numSpeakers, 4)
        XCTAssertNil(config.clustering.minSpeakers)
        XCTAssertNil(config.clustering.maxSpeakers)
    }

    func testMakeConfigLeavesAutoUnbounded() {
        let auto = FluidOfflineProcessor.makeConfig(tuning: .defaults, speakers: .auto)
        XCTAssertNil(auto.clustering.numSpeakers)
        XCTAssertNil(auto.clustering.minSpeakers)
        XCTAssertNil(auto.clustering.maxSpeakers)
    }

    /// A range reaches FluidAudio as its min/max bounds (pyannote's
    /// `min_speakers`/`max_speakers`), not as an exact count.
    func testMakeConfigPassesARangeAsBounds() {
        let config = FluidOfflineProcessor.makeConfig(
            tuning: .defaults, speakers: SpeakerCountRange(min: 12, max: 16),
        )
        XCTAssertNil(config.clustering.numSpeakers)
        XCTAssertEqual(config.clustering.minSpeakers, 12)
        XCTAssertEqual(config.clustering.maxSpeakers, 16)
    }

    func testMakeConfigPassesASingleBoundAlone() {
        let atLeast = FluidOfflineProcessor.makeConfig(
            tuning: .defaults, speakers: SpeakerCountRange(min: 3, max: nil),
        )
        XCTAssertEqual(atLeast.clustering.minSpeakers, 3)
        XCTAssertNil(atLeast.clustering.maxSpeakers)
        XCTAssertNil(atLeast.clustering.numSpeakers)

        let atMost = FluidOfflineProcessor.makeConfig(
            tuning: .defaults, speakers: SpeakerCountRange(min: nil, max: 14),
        )
        XCTAssertNil(atMost.clustering.minSpeakers)
        XCTAssertEqual(atMost.clustering.maxSpeakers, 14)
        XCTAssertNil(atMost.clustering.numSpeakers)
    }

    func testPreparePassesNonMetalConfigurationToFluidAudio() async throws {
        var receivedComputeUnits: [MLComputeUnits] = []
        var processor = FluidOfflineProcessor { _, configuration in
            receivedComputeUnits.append(configuration.computeUnits)
        }

        try await processor.prepare(speakers: .auto)

        XCTAssertEqual(receivedComputeUnits, [.cpuAndNeuralEngine])
    }

    /// The shared WeSpeaker loader (Sortformer / Nemotron 3 embeddings and
    /// the live matcher's first launch) must hand FluidAudio a configuration
    /// carrying the units it was asked for. Without one FluidAudio picks its
    /// own default, `.all` outside CI. `.cpuOnly` is no default anywhere, so
    /// it only arrives if the argument is passed through.
    func testLoadDiarizerModelsPassesRequestedComputeUnitsToFluidAudio() async {
        struct LoadNotAttempted: Error {}
        var receivedComputeUnits: [MLComputeUnits] = []
        do {
            _ = try await FluidOfflineProcessor.loadDiarizerModels(computeUnits: .cpuOnly) { configuration in
                receivedComputeUnits.append(configuration.computeUnits)
                throw LoadNotAttempted()
            }
            XCTFail("the failing load must abort the helper")
        } catch {
            XCTAssertTrue(error is LoadNotAttempted, "unexpected error: \(error)")
        }
        XCTAssertEqual(
            receivedComputeUnits, [.cpuOnly],
            "the helper must pass the requested compute units on to FluidAudio",
        )
    }
}
