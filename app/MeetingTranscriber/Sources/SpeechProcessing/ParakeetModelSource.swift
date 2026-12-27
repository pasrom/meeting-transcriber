import Core
import FluidAudio

/// The FluidAudio calls `ParakeetEngine` fetches and loads a checkpoint with,
/// named so a test can see which checkpoint each of them gets. Every step takes
/// the version, because FluidAudio's own functions fall back to v3 without one.
@MainActor
struct ParakeetModelSource {
    /// Gets the fraction of the files fetched, 1 once they are all there.
    typealias ProgressReport = @MainActor (Double) -> Void

    /// Whether the checkpoint's files are complete on disk. Never touches the network.
    var isOnDisk: @MainActor (AsrModelVersion) -> Bool
    /// Fetches the files without loading them.
    var download: @MainActor (AsrModelVersion, @escaping ProgressReport) async throws -> Void
    /// Fetches what is missing, calls `onFetched`, and returns a manager ready to decode.
    var load: @MainActor (
        _ version: AsrModelVersion, _ progress: @escaping ProgressReport, _ onFetched: @MainActor () -> Void,
    ) async throws -> AsrManager

    /// How much of the files is fetched; nil where the report does not say.
    ///
    /// FluidAudio loads the bundles one after the other, and each reports a run
    /// of its own: the download as the first half, which only the first bundle
    /// has since it fetches the whole repository, and compiling as the second.
    /// Shown as they come, the numbers would stop at 50 % and then jump between
    /// 50 and 100 for every bundle.
    nonisolated static func fetchedFraction(_ progress: DownloadProgress) -> Double? {
        switch progress.phase {
        case .listing:
            nil

        // No files to fetch: this bundle was on disk.
        case .downloading(completedFiles: _, totalFiles: 0):
            nil

        case .downloading:
            min(1, progress.fractionCompleted * 2)

        case .compiling:
            1
        }
    }

    nonisolated private static func forward(_ progress: DownloadProgress, to report: @escaping ProgressReport) {
        guard let fraction = fetchedFraction(progress) else { return }
        Task { @MainActor in report(fraction) }
    }

    static let fluidAudio = Self(isOnDisk: isOnDisk, download: download, load: load)

    private static func isOnDisk(_ version: AsrModelVersion) -> Bool {
        AsrModels.modelsExist(at: AsrModels.defaultCacheDirectory(for: version), version: version)
    }

    private static func download(_ version: AsrModelVersion, report: @escaping ProgressReport) async throws {
        _ = try await AsrModels.download(version: version) { progress in
            forward(progress, to: report)
        }
    }

    private static func load(
        _ version: AsrModelVersion, report: @escaping ProgressReport, onFetched: @MainActor () -> Void,
    ) async throws -> AsrManager {
        let models = try await AsrModels.downloadAndLoad(version: version) { progress in
            forward(progress, to: report)
        }
        onFetched()
        let manager = AsrManager(config: .default)
        try await manager.loadModels(models)
        return manager
    }
}

extension ParakeetModelSetting {
    /// The FluidAudio checkpoint behind the setting, apart so the stored
    /// setting needs no FluidAudio.
    var asrVersion: AsrModelVersion {
        switch self {
        case .v3: .v3
        case .ultra: .ultra
        }
    }
}
