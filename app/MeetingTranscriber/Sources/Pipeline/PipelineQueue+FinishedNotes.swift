import Core
import Foundation
import os.log
import ProtocolGen

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "PipelineQueue")

/// What the queue remembers of notes a run saved.
struct SavedNotes {
    /// `PipelineQueue.copySource` of them.
    let source: URL?
}

/// What the queue remembers of a transcript a run settled.
struct SettledTranscript {
    /// Nil when the app must not copy the file, or could not read it.
    let text: String?
}

/// Reporting that a job has finished its transcript or saved its meeting notes,
/// once each, when it is done.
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
        guard Self.isFileAndNoLink(url) else { return }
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

    /// The run now going has the transcript as it stays: the names are settled,
    /// and the voices the user left out are out of the file. Being done does not
    /// say that: a job also ends with a draft whose names could not be written,
    /// or were never asked for. Not for notes made later, which make no
    /// transcript.
    ///
    /// The text is taken here and not read when the job ends: the file can
    /// change while the notes are made, or be on a volume that stopped
    /// answering. Nothing is kept when nobody wants it. Where a link is in the
    /// place of the file, the text can be that of one only the app may read.
    func noteSettledTranscript(of jobID: UUID, text: String?) {
        guard wantsSettledTranscript(of: jobID), let job = job(withID: jobID), let url = job.transcriptPath else { return }
        let mayBeCopied = copySource(of: url, for: job).map(Self.isFileAndNoLink) ?? false
        settledTranscripts[jobID] = SettledTranscript(text: mayBeCopied ? text : nil)
    }

    func wantsSettledTranscript(of jobID: UUID) -> Bool {
        guard let job = job(withID: jobID), job.generatesNotesOnly != true, job.transcriptPath != nil else { return false }
        return onTranscriptFinished != nil && wantsFinishedTranscript()
    }

    /// The same where the run does not have the text in hand. The job can be
    /// gone afterwards. Of a volume that does not answer nothing is reported,
    /// not the path alone either: whether the file is there would be asked on
    /// the main actor.
    func readSettledTranscript(of jobID: UUID) async {
        guard wantsSettledTranscript(of: jobID), let job = job(withID: jobID), let url = job.transcriptPath else { return }
        var text: String?
        if let source = copySource(of: url, for: job) {
            let read = readSettledFile
            do {
                text = try await NotionExportDeadline.run(limit: settledFileReadLimit) {
                    // A thread of its own, off the pool the app's tasks share: a
                    // read that hangs cannot be ended, and enough of them there
                    // would keep the limit itself from running.
                    await withCheckedContinuation { continuation in
                        Thread.detachNewThread { continuation.resume(returning: read(source)) }
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                logger.warning("[\(job.shortID, privacy: .public)] transcript_finished_not_reported reason=not_read_in_time")
                return
            }
        }
        guard wantsSettledTranscript(of: jobID) else { return }
        settledTranscripts[jobID] = SettledTranscript(text: text)
    }

    /// The production `readSettledFile`.
    static let liveReadSettledFile: @Sendable (URL) -> String? = { isFileAndNoLink($0) ? readTranscript(at: $0) : nil }

    /// Tells `onTranscriptFinished` about a job that just became done, if its
    /// run settled the transcript. Called before the snapshot of that
    /// transition, so the answer is saved with it.
    func reportFinishedTranscript(at index: Int) {
        let job = jobs[index]
        guard let settled = settledTranscripts.removeValue(forKey: job.id), let onTranscriptFinished, wantsFinishedTranscript()
        else { return }
        let path = keptTranscript(of: job)
        guard path != nil || settled.text != nil else {
            logger.warning("[\(job.shortID, privacy: .public)] transcript_finished_not_reported reason=no_file_to_give")
            return
        }
        let isTaken = onTranscriptFinished(FinishedTranscript(
            jobID: job.id,
            title: MeetingTitle(text: job.meetingTitle, origin: job.titleOrigin ?? .placeholder),
            capture: job.capture,
            path: path,
            text: settled.text,
        ))
        // A retry of failed notes would rename it by their title.
        if isTaken, path != nil { jobs[index].useAITitleForFilenames = false }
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
        let transcriptPath = keptTranscript(of: job)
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

    /// A transcript the job does not keep is no output, also when removing it
    /// failed.
    private func keptTranscript(of job: PipelineJob) -> URL? {
        guard transcriptOutputOptions(forJobID: job.id).saveRawTranscriptSeparately, let url = job.transcriptPath else { return nil }
        return Self.isFile(url) ? url : nil
    }

    nonisolated private static func isFileAndNoLink(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
    }

    /// Whether a program can open it: through links, and not a folder.
    private static func isFile(_ url: URL) -> Bool {
        var isFolder: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder) && !isFolder.boolValue
    }
}
