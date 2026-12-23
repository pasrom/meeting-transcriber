import Core
import Foundation
import os.log

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "PipelineQueue")

/// What the queue remembers of notes a run saved.
struct SavedNotes {
    /// `PipelineQueue.copySource` of them.
    let source: URL?
}

/// Reporting that a job has saved its meeting notes, once, when it is done.
extension PipelineQueue {
    /// The run now going has the job's notes on disk: it wrote them, or a
    /// restore found that the interrupted run had. Remembered apart from
    /// `protocolPath`, which can be left from an earlier run.
    func noteSavedNotes(of jobID: UUID) {
        guard let job = job(withID: jobID) else { return }
        // Notes can quote their transcript, or hold all of it: no copy of them
        // where there would be none of the transcript. Asked now, since a
        // transcript the job does not keep is gone when the job is reported.
        let transcriptMayBeCopied = job.transcriptPath.map { copySource(of: $0, for: job) != nil } ?? true
        let source = transcriptMayBeCopied ? job.protocolPath.flatMap { copySource(of: $0, for: job) } : nil
        savedNotes[jobID] = SavedNotes(source: source)
    }

    /// This process wrote the file into `folder`, or the user picked it there.
    /// In memory only: the snapshot is an ordinary file, and a path in it proves
    /// nothing.
    ///
    /// `folder` has no link in it and is `folderForKnownFile` from before the
    /// write. The file itself is never resolved: a link that took its place
    /// meanwhile would make the file it leads to the known one. This way the
    /// copy meets the link, and fails.
    func noteKnownFile(_ url: URL, in folder: URL?, of jobID: UUID) {
        knownFiles[jobID, default: [:]][url.path] = folder?.appendingPathComponent(url.lastPathComponent)
    }

    /// Where a file the app is about to write into `dir` will be. Makes the
    /// folder, since one that is not there has no resolved path; when that
    /// fails the write that follows says so.
    static func folderForKnownFile(in dir: URL) -> URL? {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.resolvingEveryLink()
    }

    /// The user picked this file in the app. A link has no copy: it can lead
    /// somewhere else by the time the copy is made.
    func notePickedFile(_ url: URL, of jobID: UUID) {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return }
        noteKnownFile(url, in: url.deletingLastPathComponent().resolvingEveryLink(), of: jobID)
    }

    /// Where a copy of one of the job's files may be read, for somebody who may
    /// not read as much as the app: a hook. The app copies only files it made
    /// itself or the user picked. It knows that of the files of this run. For a
    /// path from the snapshot, the file has to be where the app writes them, in
    /// the output folder of now, under a name it gives this job, and no link.
    func copySource(of url: URL, for job: PipelineJob) -> URL? {
        if let known = knownFiles[job.id]?[url.path] { return known }
        guard let outputDir, ["md", "txt"].contains(url.pathExtension),
              url.deletingPathExtension().lastPathComponent.hasSuffix("_\(job.shortID)"),
              let folder = url.deletingLastPathComponent().resolvingEveryLink(),
              folder == outputDir.appendingPathComponent("protocols").resolvingEveryLink()
        else { return nil }
        let file = folder.appendingPathComponent(url.lastPathComponent)
        var info = stat()
        // One name only: a second one can belong to a file from elsewhere. Not
        // asked of the files of this run, where a second name is no sign of
        // that: the user can have given one to a file they picked.
        guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { return nil }
        return file
    }

    /// Tells `onNotesFinished` about a job that just became done, if its run
    /// saved notes. Called before the snapshot of that transition, so the
    /// answer is saved with it, and before the Notion export starts, which
    /// reads it.
    func reportFinishedNotes(at index: Int) {
        let job = jobs[index]
        guard let saved = savedNotes.removeValue(forKey: job.id), let notesPath = job.protocolPath,
              let onNotesFinished, wantsFinishedNotes()
        else { return }
        // The file can be gone again, moved by the user or with its volume,
        // and a restore only knows what the interrupted run recorded.
        guard Self.isFile(notesPath) else {
            logger.warning("[\(job.shortID, privacy: .public)] notes_finished_not_reported reason=file_missing")
            return
        }
        // A transcript the job does not keep is no output, also when removing
        // it failed.
        let keepsTranscript = transcriptOutputOptions(forJobID: job.id).saveRawTranscriptSeparately
        let transcriptPath = keepsTranscript ? job.transcriptPath.flatMap { Self.isFile($0) ? $0 : nil } : nil
        let notes = FinishedNotes(
            jobID: job.id,
            title: MeetingTitle(text: job.meetingTitle, origin: job.titleOrigin ?? .placeholder),
            capture: job.capture,
            notesPath: notesPath,
            transcriptPath: transcriptPath,
            notesSource: saved.source,
            transcriptSource: transcriptPath.flatMap { copySource(of: $0, for: job) },
        )
        if onNotesFinished(notes) { jobs[index].notesFileInUse = true }
    }

    /// Whether a program can open it: through links, and not a folder.
    private static func isFile(_ url: URL) -> Bool {
        var isFolder: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder) && !isFolder.boolValue
    }
}
