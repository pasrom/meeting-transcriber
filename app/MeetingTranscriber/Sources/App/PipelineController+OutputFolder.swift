import Core
import Foundation
import Pipeline

extension OutputDirectoryResolver {
    /// Looks for the folder and mounts its volume, and tells the user when the
    /// default one has to do.
    func recordOnlyDestination() async -> RecordOnlyDestination {
        await .production(parent: resolve(locate()))
    }
}

/// Keeping the queue on the chosen output folder while that folder comes and
/// goes: a drive that is connected later, a share that is mounted later.
extension PipelineController {
    /// A volume was mounted, which may be the one with the output folder, with
    /// the folders the saved jobs need or with the vocabulary file.
    func volumeWasMounted() async {
        // Mounts nothing itself: any volume that comes would ask for the login
        // of a share that is away.
        restoreSavedJobsAtLaunch(mounting: false)
        if settings.customVocabularyValidation == .unavailable { settings.refreshCustomVocabularyValidation() }
        await rebuildIfOutputFolderChanged(found: outputDirectory.locate(mounting: false))
        // For a queue that is on the right folder or could not be replaced; a
        // new one has just read it.
        queue.retryNamingDataOutOfReach()
    }

    /// Has `built` look for the chosen folder before each job it starts. A
    /// mount is announced, but the queue may be busy then, and a folder can
    /// come back without one.
    func followOutputFolder(with built: PipelineQueue) {
        let bookmark = settings.customOutputDirBookmark
        built.beforeNextJob = { [weak self] in
            guard let self, bookmark != nil || settings.customOutputDirBookmark != nil else { return nil }
            // It replaces nothing while a meeting waits for names it can be
            // given; the job then runs where the queue is.
            return Task { await self.reachOutputFolder() }
        }
        guard let bookmark, let folder = built.outputDir, folder != settings.defaultOutputDir else { return }
        // About this queue's folder, not the one chosen now: a job that runs
        // finishes where it started as long as it can.
        built.outputFolderStandIn = { [weak self] in
            guard let self else { return nil }
            if let found = await outputDirectory.folder(of: bookmark) {
                return isElsewhere(.custom(found), than: folder) ? .init(folder: found, isAnotherFolder: false) : nil
            }
            let now = settings.customOutputDirBookmark == bookmark
                ? settings.outputDirectoryResolution(of: bookmark, found: nil)
                : await outputDirectory.locate()
            // A cancel ends the wait like a folder that is away; the job then
            // writes nothing, so there is nothing to report.
            guard !Task.isCancelled else { return nil }
            return .init(folder: outputDirectory.resolve(now), isAnotherFolder: true)
        }
        built.outputFolderIsThere = { [weak self] in
            guard let self else { return true }
            guard let found = await outputDirectory.folder(of: bookmark, mounting: false) else { return false }
            return !isElsewhere(.custom(found), than: folder)
        }
    }

    /// The moment that decides where the next output goes: has the volume of a
    /// folder that is away mounted, moves the queue there if that worked, and
    /// tells the user if it did not. Neither a recording nor the main actor
    /// waits for it.
    func reachOutputFolder() async {
        let resolution = await outputDirectory.locate()
        rebuildIfOutputFolderChanged(found: resolution)
        _ = outputDirectory.resolve(resolution)
    }

    /// A queue just built on the default folder in place of the chosen one.
    func reachOutputFolderIfAway(from built: PipelineQueue) {
        guard settings.customOutputDirBookmark != nil, built.outputDir == settings.defaultOutputDir else { return }
        Task { [weak self] in await self?.reachOutputFolder() }
    }

    /// Where a record-only recording is written, asked once for each. It has no
    /// queue that looks for the folder.
    func recordOnlyDestination() async -> RecordOnlyDestination {
        await outputDirectory.recordOnlyDestination()
    }

    /// Whether `resolution` is the chosen folder and `folder` is not: it was
    /// away when the queue was built, or has moved since.
    func isElsewhere(_ resolution: OutputDirectoryResolution?, than folder: URL?) -> Bool {
        guard case let .custom(url) = resolution else { return false }
        return url.standardizedFileURL.path != folder?.standardizedFileURL.path
    }
}
