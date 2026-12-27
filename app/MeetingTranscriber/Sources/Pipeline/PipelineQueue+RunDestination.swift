import Core
import Foundation
import os.log

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "PipelineQueue")

/// Where a run writes when the queue's folder is not where it was.
package struct OutputFolderStandIn {
    package let folder: URL
    /// False when it is the same folder at another path, a drive that was
    /// mounted under another name.
    package let isAnotherFolder: Bool

    package init(folder: URL, isAnotherFolder: Bool) {
        self.folder = folder
        self.isAnotherFolder = isAnotherFolder
    }
}

/// The folder one run writes into: the queue's, until that is found to be away.
/// From then on the run stays with the stand-in, also when the folder comes
/// back in between, because the files of a meeting refer to each other.
@MainActor
final class RunDestination {
    fileprivate(set) var folder: URL
    fileprivate var isSettled = false

    init(folder: URL) {
        self.folder = folder
    }
}

extension PipelineQueue {
    /// Asked before a run writes, which can be hours after it started: a drive
    /// that was unplugged meanwhile must not cost the finished transcript. The
    /// job says where its files are not. Throws when the job was cancelled
    /// while this waited for the folder.
    func settle(_ destination: RunDestination, of jobID: UUID) async throws(CancellationError) {
        guard !destination.isSettled else { return }
        let answer = await outputFolderStandIn()
        try ensureStillQueued(jobID)
        guard let standIn = answer else { return }
        // Also when nothing changes: asking again can mean waiting again.
        destination.isSettled = standIn.isAnotherFolder
        guard standIn.folder != destination.folder else { return }
        destination.folder = standIn.folder
        holdScope(of: standIn.folder)
        guard standIn.isAnotherFolder else { return }
        logger.warning("Job \(jobID): output folder away, saving in another one")
        addWarning(id: jobID, Self.savedInAnotherFolderWarning)
    }

    static let savedInAnotherFolderWarning = "The output folder could not be reached; saved in another folder instead"

    /// Held as long as the queue's own: the job can wait for names, whose
    /// answer rewrites the files there.
    private func holdScope(of folder: URL) {
        guard standInFolders[folder] == nil else { return }
        standInFolders[folder] = securityScope.start(folder)
    }
}
