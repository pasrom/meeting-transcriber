import Core
import FluidAudio
import Foundation

/// The FluidAudio checkpoint behind each variant, for `CohereEngine`. Apart
/// from `CohereModelVariant` itself so the variant `AppSettings` stores does
/// not need FluidAudio.
extension CohereModelVariant {
    var model: CohereAsrConfig.Model {
        switch self {
        case .nano: .transcribe2Nano
        case .full: .transcribe2
        }
    }
}

extension CohereModelVariant {
    /// The decoder to load this variant with, given what is in its folder:
    /// FluidAudio's current one, except in a complete download from before
    /// FluidAudio 0.18.8. That has the v4 decoder, which transcribes the same,
    /// only slower. Asking for the current files would download again on the
    /// next load, and fail that load offline.
    ///
    /// `CoherePipeline.loadModels` has to be told this choice. Left to itself
    /// it takes the newest decoder whose folder exists, so an empty one beside
    /// a complete v4 download would fail every load, and nothing would fetch
    /// the rest.
    func decoder(in directory: URL) -> CoherePipeline.DecoderVariant {
        let current = model.defaultDecoderVariant
        return !Self.arePresent(requiredFiles(for: current), in: directory)
            && Self.arePresent(requiredFiles(for: .v4), in: directory) ? .v4 : current
    }

    /// The files that decoder needs. Nano has a current set of its own, because
    /// the shared one would add an FP16 decoder nothing loads.
    func requiredFiles(for decoder: CoherePipeline.DecoderVariant) -> Set<String> {
        typealias Names = ModelNames.CohereTranscribe
        let current = self == .nano ? Names.requiredModelsNanoWithWordTimestamps : Names.requiredModelsWithWordTimestamps
        guard decoder == .v4 else { return current }
        return current
            .subtracting([
                Names.decoderCacheExternalV5CompiledFile, Names.decoderCacheExternalV5Int8CompiledFile,
                Names.crossKVCompiledFile,
            ])
            .union([Names.decoderCacheExternalV4CompiledFile])
    }

    func requiredFiles(in directory: URL) -> Set<String> {
        requiredFiles(for: decoder(in: directory))
    }

    /// Every plain file exists, and every bundle has its weights. An
    /// interrupted download has only `weight.bin.partial`. Whether a bundle is
    /// complete beyond that is FluidAudio's own check.
    private static func arePresent(_ names: Set<String>, in directory: URL) -> Bool {
        names.allSatisfy { name in
            let file = name.hasSuffix(".mlmodelc") ? "\(name)/weights/weight.bin" : name
            return FileManager.default.fileExists(atPath: directory.appendingPathComponent(file).path)
        }
    }
}
