import Core
import Foundation
import os.log
import WhisperKit

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "WhisperKitLocalSnapshot")

/// Where WhisperKit keeps its downloaded models, and whether a complete copy of
/// a variant is already sitting there.
///
/// This is the one place the reason for the local-first load path is written
/// down. `WhisperKit.download` cannot serve an already-present model without the
/// network: its first step is `hubApi.getFilenames`, an unconditional GET against
/// huggingface.co, so a complete local model still fails the moment that host is
/// unreachable (issue #736). WhisperKit's own offline branch lives in
/// `HubApi.snapshot`, behind that call, and is gated on `NWPathMonitor`, which
/// reports a satisfied path when only huggingface.co is filtered rather than the
/// whole network being down. Identical in WhisperKit 1.0.0 and 1.1.0, so a
/// version pin does not undo it.
///
/// **When to delete this type:** once `WhisperKit.download` returns a local
/// snapshot without contacting the Hub, the way FluidAudio's `AsrModels.download`
/// already does with its `modelsExist` early-out. Then `loadModel()` can call the
/// downloader unconditionally again and this file goes away.
package enum WhisperKitLocalSnapshot {
    /// The repository `WhisperKit.download` defaults to, and the one the stock
    /// variants come from. Passed explicitly to the downloader as well, so the
    /// locator and the download cannot end up pointing at different repositories.
    /// A custom model names its own (`WhisperKitModelOrigin.hub`).
    package static let repoID = "argmaxinc/whisperkit-coreml"

    /// The CoreML bundles `WhisperKit.loadModels` requires before it will run.
    /// Borrowed knowledge: this mirrors the three `detectModelURL` calls there, and
    /// `testRequiredBundlesAppearInAFetchedModel` is what notices them going stale.
    static let requiredBundles = ["MelSpectrogram", "AudioEncoder", "TextDecoder"]

    /// Checked per file rather than per directory, because the Hub downloader
    /// creates a bundle directory only immediately before moving the first file
    /// into it: an interrupted download leaves directories without contents, so a
    /// present directory proves nothing while a file at its final path is whole.
    static let requiredFiles = ["coremldata.bin", "model.mil", "weights/weight.bin"]

    /// The tokenizer files `WhisperKit.loadTokenizerIfNeeded` can read from a model
    /// folder. Its search order is the shared cache
    /// (`models/openai/whisper-<detected size>`) first, the model folder second, and
    /// the Hub as the fallback when neither has a tokenizer or the local one fails
    /// to parse. Only a picked folder has to carry them: it is never downloaded, so
    /// without them a load on a machine without that cache needs the network after
    /// all. A Hub variant is not checked for them, because the stock ones do not
    /// ship them and get the tokenizer through the download cache instead.
    static let requiredTokenizerFiles = ["tokenizer.json", "tokenizer_config.json"]

    /// Where WhisperKit keeps models and tokenizers in this app: the one source of
    /// truth for the download, the pipe's tokenizer lookup and the locator below,
    /// so they cannot point at different places.
    ///
    /// Not the library default `Documents/huggingface`, which iCloud "Desktop &
    /// Documents" uploads, about 1 GB per variant (issue #640). Not `Caches`
    /// either: a purge there means a silent gigabyte download, or a failed load
    /// offline. In the sandboxed build it resolves inside the container.
    ///
    /// The bare path, for lookups that must not touch the disk. Anything that
    /// writes there goes through `downloadBase`.
    package static let downloadBaseLocation = AppPaths.dataDir.appendingPathComponent("huggingface", isDirectory: true)

    /// `downloadBaseLocation`, created and excluded from backup on first access,
    /// once per process. What WhisperKit is handed as `downloadBase`, so no
    /// download can reach the folder before it is prepared.
    static let downloadBase: URL = {
        prepareDownloadBase(downloadBaseLocation)
        return downloadBaseLocation
    }()

    /// Create `base` and exclude it from Time Machine, the one advantage `Caches`
    /// would have had for re-downloadable weights. Best effort: a folder that
    /// cannot be marked is still a working download base.
    static func prepareDownloadBase(_ base: URL, fileManager: FileManager = .default) {
        var base = base
        do {
            try fileManager.createDirectory(at: base, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try base.setResourceValues(values)
        } catch {
            logger.warning("Could not prepare the WhisperKit download folder: \(String(describing: type(of: error)), privacy: .public)")
        }
    }

    /// The root WhisperKit's own downloader writes into. Taken from
    /// `HubApiWrapper`, the API published for exactly this ("callers outside
    /// ArgmaxCore have no dependency on the internal Hub types"), instead of
    /// rebuilding the `models/<repo>` layout by hand, so the two cannot drift.
    static var defaultRepoRoot: URL {
        repoRoot(for: repoID)
    }

    /// The root the downloader writes `repoID`'s variants into, so a custom
    /// repository is looked up where its own download put it.
    package static func repoRoot(for repoID: String) -> URL {
        hub.localRepoLocation(HubApiWrapper.Repo(id: repoID, type: .models))
    }

    /// Kept rather than built per call: every `HubApiWrapper` starts its own
    /// network path monitor. Built on the bare location, because a lookup has no
    /// reason to create the folder.
    private static let hub = HubApiWrapper(downloadBase: downloadBaseLocation)

    /// The folder holding a complete copy of `variant`, or nil when anything
    /// required is missing. Pure path and existence checks, never the network.
    ///
    /// "Complete" means the CoreML bundles, not everything a load needs. The tokenizer
    /// lives in a separate `models/openai/whisper-*` folder that `WhisperKit.init`
    /// resolves on its own and fetches from the Hub when it is absent, so a model
    /// folder copied in by hand without that cache still fails offline, and the
    /// warning will blame the local model. Both normally arrive together, because the
    /// same download writes them.
    ///
    /// Deliberately stricter than the library in two ways, both of which only ever
    /// cost a download that would have happened anyway. The variant is an exact
    /// folder name, where WhisperKit's downloader matches the glob `*<variant>/*`
    /// and can select a neighbour. And only `.mlmodelc` counts, where
    /// `ModelUtilities.detectModelURL` also accepts `.mlpackage`; the six variants
    /// this app offers ship compiled, and a hypothetical `.mlpackage` copy would
    /// download rather than load wrongly.
    static func locate(variant: String, in repoRoot: URL) -> URL? {
        let folder = repoRoot.appendingPathComponent(variant, isDirectory: true)
        guard let missing = firstMissingFile(in: folder) else { return folder }
        // Logged because rejecting a folder that is actually there is the failure
        // mode of stale borrowed names, and it would otherwise be silent: every load
        // would quietly go back to the download and reintroduce issue #736 offline.
        // Names only, no path, which would carry the account name.
        if FileManager.default.fileExists(atPath: folder.path) {
            logger.warning(
                "Local model \(variant, privacy: .public) rejected: missing \(missing, privacy: .public)",
            )
        }
        return nil
    }

    /// Why a picked model folder cannot be loaded, or nil when it can. Shared by the
    /// Settings validation line and the load, so both report the same reason.
    static func checkModelFolder(_ folder: URL) -> WhisperKitModelError? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory),
              isDirectory.boolValue
        else { return .folderUnavailable }
        return firstMissingFile(in: folder, includingTokenizer: true).map(WhisperKitModelError.folderIncomplete)
    }

    /// The first file a load needs that `folder` lacks, relative to it, or nil when
    /// every one is there. Checks the CoreML bundles file by file (see
    /// `requiredFiles`), plus the tokenizer when `includingTokenizer` is set, which
    /// only a folder that is never downloaded needs (see `requiredTokenizerFiles`).
    static func firstMissingFile(in folder: URL, includingTokenizer: Bool = false) -> String? {
        requiredPaths(includingTokenizer: includingTokenizer)
            .first { !FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path) }
    }

    /// Every file `firstMissingFile` checks, relative to the model folder.
    static func requiredPaths(includingTokenizer: Bool = false) -> [String] {
        let bundles = requiredBundles.flatMap { bundle in
            requiredFiles.map { "\(bundle).mlmodelc/\($0)" }
        }
        return includingTokenizer ? bundles + requiredTokenizerFiles : bundles
    }
}
