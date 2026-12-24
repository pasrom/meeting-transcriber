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
        try writeModelFiles(.nano, partialIn: ModelNames.CohereTranscribe.decoderCacheExternalV5Int8CompiledFile)

        let (loads, reason) = await loadOffline(.nano)

        XCTAssertEqual(loads, [], "the load ran on a bundle with a partial download")
        XCTAssertEqual(
            reason?.contains(ModelNames.CohereTranscribe.decoderCacheExternalV5Int8CompiledFile), true, reason ?? "no reason",
        )
    }

    /// The control for the two above: the same files, complete, load offline.
    /// They hold only Nano's own INT8 decoder, so asking for the full model's
    /// FP16 one as well, 151 MB that nothing would load, fails here too.
    func testCompleteModelFilesLoadOffline() async throws {
        try writeModelFiles(.nano)

        let (loads, reason) = await loadOffline(.nano)

        XCTAssertEqual(loads, [.nano], reason ?? "")
    }

    /// A complete download from before FluidAudio 0.18.8 has the v4 decoder and
    /// no cross-attention model. It must neither be fetched again nor fail offline.
    func testACompleteEarlierDownloadStillLoadsOffline() async throws {
        for variant in CohereModelVariant.allCases {
            try writeModelFiles(variant, files: Self.earlierFiles)

            let (loads, reason) = await loadOffline(variant)

            XCTAssertEqual(loads, [variant], reason ?? "")
        }
    }

    /// A folder of a newer file without its weights, left by an interrupted
    /// download, must not decide the load: FluidAudio on its own would take the
    /// new decoder for present, and the old complete download would never load.
    func testAnEmptyNewerFolderDoesNotReplaceACompleteEarlierDownload() async throws {
        typealias Names = ModelNames.CohereTranscribe
        for (variant, decoder) in [
            (CohereModelVariant.nano, Names.decoderCacheExternalV5Int8CompiledFile), (.full, Names.decoderCacheExternalV5CompiledFile),
        ] {
            try writeModelFiles(variant, files: Self.earlierFiles)
            let engine = CohereEngine(modelsRoot: root)
            for name in [decoder, Names.crossKVCompiledFile] {
                try FileManager.default.createDirectory(
                    at: engine.modelDirectory(variant).appendingPathComponent(name), withIntermediateDirectories: true,
                )
            }

            let (loads, reason) = await loadOffline(engine, variant)

            XCTAssertEqual(loads, [variant], reason ?? "")
            XCTAssertEqual(engine.requestedDecoder, .v4)
        }
    }

    /// The current files are loaded with the current decoder.
    func testCurrentFilesAskForTheCurrentDecoder() async throws {
        try writeModelFiles(.nano)
        let engine = CohereEngine(modelsRoot: root)

        _ = await loadOffline(engine, .nano)

        XCTAssertEqual(engine.requestedDecoder, .v5Int8)
    }

    /// An earlier download that never finished moves to the current files.
    func testAnIncompleteEarlierDownloadAsksForTheCurrentFiles() async throws {
        try writeModelFiles(
            .nano, files: Self.earlierFiles, withoutWeightsIn: ModelNames.CohereTranscribe.decoderCacheExternalV4CompiledFile,
        )

        let (loads, reason) = await loadOffline(.nano)

        XCTAssertEqual(loads, [])
        XCTAssertEqual(
            reason?.contains(ModelNames.CohereTranscribe.decoderCacheExternalV5Int8CompiledFile), true, reason ?? "no reason",
        )
    }

    /// What FluidAudio downloads for Nano now.
    private static let nanoFiles = ModelNames.CohereTranscribe.requiredModelsNanoWithWordTimestamps

    /// What FluidAudio 0.18.7 downloaded for either variant.
    private static let earlierFiles: Set<String> = [
        ModelNames.CohereTranscribe.encoderV3CompiledFile,
        ModelNames.CohereTranscribe.decoderCacheExternalV4CompiledFile,
        ModelNames.CohereTranscribe.alignmentHeadCompiledFile,
        ModelNames.CohereTranscribe.alignmentTokenizer,
        ModelNames.CohereTranscribe.vocab,
    ]

    /// Loads with the real file check and FluidAudio's offline mode on, so a
    /// download it would start fails instead of reaching the network.
    private func loadOffline(_ variant: CohereModelVariant) async -> (loads: [CohereModelVariant], reason: String?) {
        await loadOffline(CohereEngine(modelsRoot: root), variant)
    }

    private func loadOffline(_ engine: CohereEngine, _ variant: CohereModelVariant) async -> (loads: [CohereModelVariant], reason: String?) {
        var loads: [CohereModelVariant] = []
        engine.applyVariant(variant)
        engine.installModelLoadForTesting(checksFiles: true) { loads.append($0) }
        let wasOffline = ModelHub.offlineMode
        ModelHub.offlineMode = true
        defer { ModelHub.offlineMode = wasOffline }
        await engine.loadModel()
        return (loads, engine.loadFailureReason)
    }

    /// The given files in a variant's folder, shaped as FluidAudio's cache check
    /// reads them: each bundle with `coremldata.bin`, a `model.mil` naming its
    /// weights, and the weights. No model in them; nothing here loads them.
    private func writeModelFiles(
        _ variant: CohereModelVariant, files: Set<String> = CohereEngineModelFilesTests.nanoFiles, withoutWeightsIn noWeights: String? = nil,
        partialIn partial: String? = nil,
    ) throws {
        let root = root
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        let dir = CohereEngine(modelsRoot: root).modelDirectory(variant)
        if let partial { XCTAssertTrue(files.contains(partial), "\(partial) is not written") }
        for name in files {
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
            if name != noWeights, name != partial {
                try Data("w".utf8).write(to: weights.appendingPathComponent("weight.bin"))
            }
            if name == partial {
                try Data("w".utf8).write(to: weights.appendingPathComponent("weight.bin.partial"))
            }
        }
    }
}
