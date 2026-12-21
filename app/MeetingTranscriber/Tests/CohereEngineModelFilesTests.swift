@testable import Core
import FluidAudio
@testable import MeetingTranscriber
@testable import SpeechProcessing
import XCTest

/// `CohereEngine` deciding from FluidAudio's own cache check whether the model
/// files on disk can be loaded: the CoreML load is replaced, the file check is
/// not. The bundles written here carry no model and are never loaded.
@MainActor
final class CohereEngineModelFilesTests: XCTestCase {
    /// A folder of its own, removed after the test that writes into it.
    private let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("cohere-model-files-tests-\(UUID().uuidString)", isDirectory: true)

    /// A bundle whose weights never arrived passes a check for its folder but
    /// not FluidAudio's own check, which reads what `model.mil` references.
    /// The load must not be attempted on it; the files are fetched again,
    /// which offline mode turns into an error naming the bundle.
    func testABundleMissingItsWeightsIsFetchedAgainNotLoaded() async throws {
        try writeModelFiles(.nano, withoutWeightsIn: ModelNames.CohereTranscribe.encoderV3CompiledFile)

        let (loads, reason) = await loadOffline(.nano)

        XCTAssertEqual(loads, [], "the load ran on a bundle without weights")
        XCTAssertEqual(reason?.contains(ModelNames.CohereTranscribe.encoderV3CompiledFile), true, reason ?? "no reason")
    }

    /// An interrupted download leaves a `.partial` file next to the weights.
    func testABundleWithAPartialDownloadIsFetchedAgainNotLoaded() async throws {
        try writeModelFiles(.nano, partialIn: ModelNames.CohereTranscribe.decoderCacheExternalV4CompiledFile)

        let (loads, reason) = await loadOffline(.nano)

        XCTAssertEqual(loads, [], "the load ran on a bundle with a partial download")
        XCTAssertEqual(
            reason?.contains(ModelNames.CohereTranscribe.decoderCacheExternalV4CompiledFile), true, reason ?? "no reason",
        )
    }

    /// The control for the two above: the same files, complete, load offline.
    func testCompleteModelFilesLoadOffline() async throws {
        try writeModelFiles(.nano)

        let (loads, reason) = await loadOffline(.nano)

        XCTAssertEqual(loads, [.nano], reason ?? "")
    }

    /// Loads with the real file check and FluidAudio's offline mode on, so a
    /// download it would start fails instead of reaching the network.
    private func loadOffline(_ variant: CohereModelVariant) async -> (loads: [CohereModelVariant], reason: String?) {
        var loads: [CohereModelVariant] = []
        let engine = CohereEngine(modelsRoot: root)
        engine.applyVariant(variant)
        engine.installModelLoadForTesting(checksFiles: true) { loads.append($0) }
        let wasOffline = ModelHub.offlineMode
        ModelHub.offlineMode = true
        defer { ModelHub.offlineMode = wasOffline }
        await engine.loadModel()
        return (loads, engine.loadFailureReason)
    }

    /// The required files of a variant, shaped as FluidAudio's cache check
    /// reads them: each bundle with `coremldata.bin`, a `model.mil` naming its
    /// weights, and the weights. No model in them; nothing here loads them.
    private func writeModelFiles(
        _ variant: CohereModelVariant, withoutWeightsIn noWeights: String? = nil, partialIn partial: String? = nil,
    ) throws {
        let root = root
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        let dir = CohereEngine(modelsRoot: root).modelDirectory(variant)
        for name in ModelNames.CohereTranscribe.requiredModelsWithWordTimestamps {
            let url = dir.appendingPathComponent(name)
            guard name.hasSuffix(".mlmodelc") else {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                try Data("{}".utf8).write(to: url)
                continue
            }
            let weights = url.appendingPathComponent("weights", isDirectory: true)
            try fm.createDirectory(at: weights, withIntermediateDirectories: true)
            try Data("x".utf8).write(to: url.appendingPathComponent("coremldata.bin"))
            try Data(#"program(1.0) { w = const(path = string("@model_path/weights/weight.bin")); }"#.utf8)
                .write(to: url.appendingPathComponent("model.mil"))
            if name != noWeights {
                try Data("w".utf8).write(to: weights.appendingPathComponent("weight.bin"))
            }
            if name == partial {
                try Data("w".utf8).write(to: weights.appendingPathComponent("weight.bin.partial"))
            }
        }
    }
}
