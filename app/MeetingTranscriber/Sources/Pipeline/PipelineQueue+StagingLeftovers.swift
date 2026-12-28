import Core
import Foundation
import os.log

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "PipelineQueue")

/// Where recordings left in staging go.
package struct LeftoverDestination: Sendable {
    let root: URL
    /// A folder the user chose is never created: missing means that its drive
    /// is away.
    let mustExist: Bool

    package init(root: URL, mustExist: Bool) {
        self.root = root
        self.mustExist = mustExist
    }
}

/// What one call of `moveRecordingsLeftInStaging` moved.
package struct MovedLeftovers: Sendable {
    package let root: URL
    /// The files that arrived, per recording, and what its job wrote.
    package let recordings: [(files: [URL], output: URL?)]
    /// Recordings with nothing left in staging.
    package let completed: Int
}

/// Recordings a move to the output folder left behind in staging: the folder
/// could not be written, its drive was away, or the app quit half-way.
package extension PipelineQueue {
    internal var stagingLeftovers: StagingLeftoverList {
        StagingLeftoverList(logDir: logDir)
    }

    /// Move the recordings in `StagingLeftoverList` that no job refers to into
    /// `<root>/recordings`, under the name their job would have given them.
    /// Orphan recovery passes these by and no job offers them, so without this
    /// they stay out of sight for good. Moved only: never processed or sent.
    ///
    /// Works on a queue without an engine too, which is what there is at launch
    /// until something is processed. `destination` is asked only when there is
    /// something to move, and nil leaves everything for the next call. `report`
    /// is called when files have moved.
    ///
    /// A recording that could not be moved although the folder was there is not
    /// tried again on that folder before the next launch: a full drive would be
    /// filled again on every mount.
    func moveRecordingsLeftInStaging(
        to destination: () -> LeftoverDestination?, report: @escaping @MainActor (MovedLeftovers) -> Void,
    ) {
        let waiting = leftoversToMove()
        guard !waiting.isEmpty, let target = destination() else { return }
        let (root, rootKey) = (target.root, target.root.standardizedFileURL.path)
        let left = waiting.filter { inFlightRuns.refusedLeftovers[$0.stem] != rootKey }
        guard !left.isEmpty else { return }

        let claim = inFlightRuns.beginMoving(left.flatMap(\.files))
        let (staging, move, scope) = (stagingDir, moveRecordingFile, securityScope)
        lastLeftoverMove = Task { [self] in
            // The folder is looked at off the main actor too: a share that hangs would hold up the menu.
            let (moved, isThere) = await Task.detached(priority: .utility) {
                let opened = scope.start(root)
                defer { if opened { scope.stop(root) } }
                func rootExists() -> Bool {
                    FileManager.default.fileExists(atPath: root.path)
                }
                guard !target.mustExist || rootExists() else { return ([[URL]](), false) }
                let recordings = root.appendingPathComponent("recordings")
                let moved = left.map { leftover in
                    Self.persistAudioToOutput(
                        ctx: Self.context(for: leftover), outputDir: recordings, stagingDir: staging, move: move,
                    ).moved
                }
                return (moved, rootExists())
            }.value
            inFlightRuns.endMoving(claim)

            let kept = left.filter { !Self.filesPresent(of: $0).isEmpty }
            let done = left.filter { !kept.contains($0) }
            if !done.isEmpty { stagingLeftovers.replaceEntries(naming: done.flatMap(\.files)) }
            // Not when the drive went away: it may come back.
            if isThere { kept.forEach { inFlightRuns.refusedLeftovers[$0.stem] = rootKey } }
            logger.info("staging_leftovers moved=\(done.count, privacy: .public) kept=\(kept.count, privacy: .public)")
            let arrived = zip(moved, left).filter { !$0.0.isEmpty }.map { (files: $0, output: $1.output) }
            if !arrived.isEmpty { report(MovedLeftovers(root: root, recordings: arrived, completed: done.count)) }
        }
    }

    /// Notification text for recordings `moveRecordingsLeftInStaging` moved.
    static func leftoversMovedMessage(count: Int, root: URL) -> String {
        let folder = root.appendingPathComponent("recordings").path
        return (count == 1 ? "A recording that" : "\(count) recordings that")
            + " could not be moved earlier \(count == 1 ? "is" : "are") now in \(folder)."
    }
}

extension PipelineQueue {
    /// Put the recording of `ctx` on the list, or take it off, by whether any
    /// of its files still waits in staging. Returns whether one does.
    @discardableResult
    func noteWhatIsLeftInStaging(of ctx: JobContext, destination: URL) -> Bool {
        let files = [ctx.mixPath, ctx.appPath, ctx.micPath].compactMap(\.self)
        let left = Self.leftInStaging(files, stagingDir: stagingDir, destination: destination)
        func ifLeft(_ file: URL?) -> URL? {
            file.flatMap { left.contains($0) ? $0 : nil }
        }
        stagingLeftovers.replaceEntries(naming: files, with: left.isEmpty ? nil : StagingLeftover(
            stem: ctx.slug, mix: ifLeft(ctx.mixPath), app: ifLeft(ctx.appPath), mic: ifLeft(ctx.micPath),
            output: stagingLeftovers.output(ofStem: ctx.slug),
        ))
        return !left.isEmpty
    }

    /// The restored jobs that would run a recording another job was already
    /// finished with or removed from: the list has it under that one's name.
    /// It happens to a job an older version could not read: its recording was
    /// taken up as a new meeting, and could not be moved afterwards.
    ///
    /// The ledger alone cannot say so: it also holds the recording of a failed
    /// job, which a quit during its retry brings back.
    func jobsFinishedUnderAnotherName(in restored: [PipelineJob]) -> Set<UUID> {
        let leftovers = stagingLeftovers.load()
        let finished = restored.filter { job in
            job.state == .waiting && leftovers.contains { leftover in
                leftover.mix != nil && leftover.mix?.standardizedFileURL == job.mixPath?.standardizedFileURL
                    && ![job.artifactStem, job.namingSlug].contains(leftover.stem)
            }
        }
        for job in finished {
            logger.warning("[\(job.shortID, privacy: .public)] restored_job_dropped recording_finished_under_another_name")
        }
        return Set(finished.map(\.id))
    }
}

private extension PipelineQueue {
    /// The listed recordings that are still there and free to move.
    func leftoversToMove() -> [StagingLeftover] {
        let listed = stagingLeftovers.load()
        guard !listed.isEmpty else { return [] }
        let gone = listed.filter { Self.filesPresent(of: $0).isEmpty }
        if !gone.isEmpty { stagingLeftovers.replaceEntries(naming: gone.flatMap(\.files)) }
        guard gone.count < listed.count, let inUse = audioPathsInUse() else { return [] }
        return listed.filter { leftover in
            leftover.namesAFile && !gone.contains(leftover) && !leftover.files.contains { inUse.contains($0.standardizedFileURL.path) }
        }
    }

    nonisolated static func filesPresent(of leftover: StagingLeftover) -> [URL] {
        leftover.files.filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// The files a job, a run or another move has. A queue without an engine
    /// has not read the saved jobs, a failed one with its recording among them,
    /// so the snapshot answers for it. Nil when that cannot be read.
    func audioPathsInUse() -> Set<String>? { // swiftlint:disable:this discouraged_optional_collection
        guard !savedJobsAreUnknown else { return nil }
        var listed = jobs
        var unreadable = filesOfUnreadableJobs
        if engine == nil {
            do {
                listed += try PipelineSnapshotStore.latestJobs(in: logDir) ?? []
                unreadable += try PipelineSnapshot.filesOfUnreadableJobs(in: logDir)
            } catch {
                return nil
            }
        }
        return Set((listed.flatMap(\.audioPaths) + unreadable).map(\.standardizedFileURL.path))
            .union(inFlightRuns.claimedAudioPaths).union(inFlightRuns.movingRecordings)
    }

    /// The job is gone; the move needs its files and their name.
    nonisolated static func context(for leftover: StagingLeftover) -> JobContext {
        JobContext(
            jobID: UUID(), shortID: "leftover", title: "", mixPath: leftover.mix, appPath: leftover.app,
            micPath: leftover.mic, micDelay: 0, participants: [], slug: leftover.stem,
        )
    }
}
