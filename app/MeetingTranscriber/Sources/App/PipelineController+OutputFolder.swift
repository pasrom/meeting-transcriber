import Core
import Foundation
import Pipeline

/// Keeping the queue on the chosen output folder while that folder comes and
/// goes: a drive that is connected later, a share that is mounted later.
extension PipelineController {
    /// A volume was mounted, which may be the one with the output folder or
    /// with the folders the saved jobs need.
    func volumeWasMounted() {
        restoreSavedJobsAtLaunch()
        rebuildIfOutputFolderChanged()
    }

    /// Has `built` look for the chosen folder before each job it starts. A
    /// mount is announced, but the queue may be busy then, and a folder can
    /// come back without one.
    func followOutputFolder(with built: PipelineQueue) {
        built.beforeNextJob = { [weak self, weak built] in
            guard let self, chosenFolderIsElsewhere(than: built?.outputDir) else { return nil }
            // A task, because the queue asks from the middle of an enqueue or
            // of the end of another job. It replaces nothing while a meeting
            // waits for names; the job then runs where the queue is.
            return Task { self.rebuildIfOutputFolderChanged() }
        }
    }

    /// Whether the chosen folder can be reached and is not `folder`: it was
    /// away when the queue was built, or has moved since.
    func chosenFolderIsElsewhere(than folder: URL?) -> Bool {
        guard case let .custom(url) = settings.outputDirectoryResolution else { return false }
        return url.standardizedFileURL.path != folder?.standardizedFileURL.path
    }
}
