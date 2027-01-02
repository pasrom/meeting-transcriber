import Audio
import AudioTapLib
import Core
import Foundation
import ProtocolGen
import SpeechProcessing

package enum JobState: String, Codable {
    case waiting
    case transcribing
    case diarizing
    // swiftlint:disable:next raw_value_for_camel_cased_codable_enum
    case generatingProtocol
    // swiftlint:disable:next raw_value_for_camel_cased_codable_enum
    case speakerNamingPending
    case done
    case error

    /// A finished state the pipeline won't move out of on its own.
    package var isTerminal: Bool {
        self == .done || self == .error
    }

    /// Human-readable label for this job state.
    package var label: String {
        switch self {
        case .waiting: "Waiting..."
        case .transcribing: "Transcribing..."
        case .diarizing: "Diarizing..."
        case .generatingProtocol: "Generating Meeting Notes..."
        case .speakerNamingPending: "Name Speakers..."
        case .done: "Done"
        case .error: "Error"
        }
    }
}

/// Page creation alone does not mean that all protocol blocks were exported.
package enum NotionExportStatus: String, Codable {
    case inProgress = "in_progress"
    case failed
    case completed
}

/// Where a job's audio sits once stage 3 has handed it to the output folder:
/// the destination for a slot that was actually moved, the original source for
/// every other outcome, including a move that failed. Reporting the intent
/// instead would put a path on the job that nothing can open, and the
/// processed-recordings ledger would record it while the real file waited in
/// staging to be re-picked as an orphan.
struct RelocatedAudioPaths {
    let mix: URL?
    let app: URL?
    let mic: URL?
}

package struct PipelineJob: Identifiable, Codable {
    package let id: UUID

    /// Short 8-hex-char form of `id`, used as a `[xxxxxxxx]` log prefix to
    /// correlate diagnostic lines across the transcribe → diarize → protocol
    /// stages of the same job.
    var shortID: String {
        Self.shortID(for: id)
    }

    /// Same format, callable when only the UUID is in scope.
    static func shortID(for id: UUID) -> String {
        String(id.uuidString.prefix(8).lowercased())
    }

    package let meetingTitle: String
    /// Whether `meetingTitle` names the meeting or was made up by the app.
    /// nil for a job from a snapshot written before this field, which counts
    /// as `.placeholder`.
    let titleOrigin: MeetingTitleOrigin?
    /// The title the meeting-notes prompt may see: the meeting's own, never
    /// one the app made up.
    var promptTitle: String? {
        titleOrigin == .meeting ? meetingTitle : nil
    }

    package let appName: String
    /// nil when the job is a paired-import without a `_mix.wav` source — the
    /// pipeline mixes `appPath`+`micPath` directly to the workdir `mix_16k.wav`
    /// in that case, so no persistent mix file is written.
    ///
    /// Settable only from inside this file, so `recordRelocatedAudio` below
    /// stays the single writer after enqueue. Any other reassignment silently
    /// changes what the processed-recordings ledger records and what the
    /// snapshot restore judges the job by, and both failures are invisible.
    package private(set) var mixPath: URL?
    private(set) var appPath: URL?
    private(set) var micPath: URL?
    let micDelay: TimeInterval
    /// The stretches of the mic track the user muted, in seconds of that track.
    /// Optional because a snapshot from before this field must still decode.
    private(set) var micMuteIntervals: [MicMuteInterval]? // swiftlint:disable:this discouraged_optional_collection
    package let participants: [String]
    package let enqueuedAt: Date
    /// First terminal transition of this pipeline run, also kept across a notes-only retry.
    var finishedAt: String?
    /// Wall-clock time the recording started (meeting start), captured directly
    /// by the recorder at start (`RecordingResult.recordingStartDate`), not
    /// derived from `systemUptime` (which freezes during sleep). Used to anchor
    /// the output-file basename so the filename reflects when the meeting happened,
    /// not when the pipeline processed it. A re-import and a recovered recording
    /// take it from their sidecar. `nil` without one, and for legacy snapshots
    /// persisted before this field existed. Output artifact names fall back to `enqueuedAt`, but
    /// protocol prompts must preserve `nil` so they never treat processing time
    /// as authoritative meeting context.
    var meetingStartTime: Date?

    /// When this app recorded the meeting, for a job made from a recording it
    /// ended itself. Nil for every other job (imports, uploads, picked
    /// transcripts, recovered recordings) and for one from a snapshot written
    /// before this field. Apart from `meetingStartTime`, which a re-import sets
    /// too: a consumer that matches its own observations by time must not
    /// match one recording twice.
    let capture: CaptureWindow?

    /// Timestamp used only for output artifact names. Imports and
    /// recordings recovered without a sidecar have no meeting start, so their
    /// filenames use enqueue time.
    /// Record where stage 3 left this job's audio.
    ///
    /// Until this existed, a relocated job kept naming the staging path the
    /// move had just emptied, so the snapshot restore discarded it although the
    /// audio was sitting in the output folder, and the ledger recorded a path
    /// that no longer existed.
    /// The mix file, the one a duplicate run would read first, as a list.
    var mixPaths: [URL] {
        [mixPath].compactMap(\.self)
    }

    /// Every audio file the job references.
    var audioPaths: [URL] {
        [mixPath, appPath, micPath].compactMap(\.self)
    }

    mutating func recordRelocatedAudio(_ paths: RelocatedAudioPaths) {
        mixPath = paths.mix
        appPath = paths.app
        micPath = paths.mic
    }

    /// The single writer for the Notion page fields. Called as soon as the page
    /// exists, before its blocks are appended, so a failed append can be
    /// finished by the next retry rather than becoming a second page.
    mutating func recordNotionPage(_ page: NotionPageResult, databaseID: String) {
        notionPageID = page.pageID
        if let url = page.url.flatMap(Self.trustedNotionURL) {
            notionPageURL = url
        }
        notionDatabaseID = databaseID
    }

    /// This URL is later handed to `NSWorkspace.open`, so only a Notion https page qualifies.
    static func trustedNotionURL(_ string: String) -> URL? {
        guard let url = URL(string: string), url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased() else { return nil }
        let isNotion = ["notion.com", "notion.so", "notion.site"].contains { host == $0 || host.hasSuffix(".\($0)") }
        return isNotion ? url : nil
    }

    mutating func beginNotionExport(speakerNames: [String], localBackupSaved: Bool = false) {
        notionExportStatus = .inProgress
        notionExportSpeakerNames = speakerNames
        notionExportBackupSaved = localBackupSaved ? true : nil
    }

    mutating func finishNotionExport(succeeded: Bool) {
        notionExportStatus = succeeded ? .completed : .failed
        notionExportBackupSaved = nil
    }

    /// The export stopped with this run's Markdown already on disk, so a restore
    /// can offer the retry instead of generating the protocol again.
    var hasInterruptedNotionExportWithBackup: Bool {
        notionExportStatus == .inProgress && notionExportBackupSaved == true
    }

    var hasCompletedNotionExport: Bool {
        notionExportStatus == .completed
    }

    /// Whether the protocol exists somewhere: on disk or as a Notion page.
    var hasSavedProtocol: Bool {
        protocolPath != nil || hasCompletedNotionExport
    }

    /// Whether a failed export has a Markdown backup recorded to retry from.
    /// State only, never the file system, so a view body can ask it; a file
    /// removed behind the app's back is found, and reported, by the retry.
    package var hasRetryableNotionBackup: Bool {
        state == .done && notionExportStatus == .failed && protocolPath != nil
    }

    package var hasPendingNotionExport: Bool {
        notionExportStatus == .inProgress || notionExportStatus == .failed
    }

    /// A finished meeting whose notes failed, with a transcript recorded to
    /// make them from. State only, never the file system, so a view body can
    /// ask it; the retry checks the transcript itself.
    package var hasRetryableMeetingNotes: Bool {
        state == .done && notesFailure != nil && transcriptPath != nil
    }

    /// A finished job that stays listed, and in the snapshot, until the user
    /// acts on it: an export to retry or discard, or notes to retry or dismiss.
    package var isHeldAfterCompletion: Bool {
        hasPendingNotionExport || hasRetryableMeetingNotes
    }

    var artifactStartTime: Date {
        meetingStartTime ?? enqueuedAt
    }

    /// The stem a run writes this job's transcript, protocol and relocated
    /// audio under. Built only from fields every snapshot holds, so a restore
    /// computes the same stem the interrupted run used.
    ///
    /// A run of an earlier version that saved files under the whole of a long
    /// title keeps that stem, so a second run replaces them instead of
    /// leaving them beside new ones. Not when some file of the job would no
    /// longer fit under it: that is what failed such a run.
    var artifactStem: String {
        let whole = stemWithWholeTitle
        if namingSlug == whole, whole.utf8.count <= Self.maxStemBytes { return whole }
        return SpeakerNamingStore.slug(title: meetingTitle, jobID: id, startTime: artifactStartTime)
    }

    /// The stem versions before the title was cut to a length used. The same
    /// as `artifactStem` for a title that needs no cut.
    var stemWithWholeTitle: String {
        ProtocolGenerator.basename(
            title: meetingTitle, startTime: artifactStartTime, shortID: shortID, cutsLongTitles: false,
        )
    }

    /// A file name holds 255 bytes. The longest one made from a stem is a
    /// 16 kHz track while it is copied to another volume:
    /// `.<stem>_app_16k.wav.partial`.
    private static let maxStemBytes = 255 - ".\(SpeakerNamingStore.appTrackSuffix).partial".utf8.count

    package internal(set) var state: JobState
    package internal(set) var error: String?
    package internal(set) var warnings: [String]

    /// Which of a dual-source recording's tracks had audio to transcribe. Nil
    /// for a single-source job and for snapshots written before this field
    /// existed.
    ///
    /// The fact, not its wording: the warning and the transcript note are
    /// rendered from it at the point of use, the diarization stage reads it to
    /// avoid handing an empty track to the diarizer, and a later consumer can
    /// ask which track was dropped without matching English. Same shape as
    /// `echo` below, which stores the verdict and leaves the sentence to the
    /// reader. It has to live on the job because the transcript is rendered
    /// again after the pipeline finishes, by the late re-diarization.
    var trackViability: DualTrackViability?
    /// The echo detector's verdict, once the transcription stage has run it.
    /// Nil for single-source jobs and whenever no verdict was possible.
    var echo: EchoDetectionDTO?
    package internal(set) var transcriptPath: URL?
    /// Whether the lines of the saved transcript name who speaks, taken from
    /// the segments it was rendered from. The meeting-notes prompt explains the
    /// speaker labels when they do. Nil for a transcript the user picked and in
    /// snapshots written before this field existed: only the text is left to ask.
    var transcriptHasSpeakers: Bool? // swiftlint:disable:this discouraged_optional_boolean
    package internal(set) var protocolPath: URL?
    /// True once somebody outside the app was told where `protocolPath` is, so
    /// a successful Notion export must not delete it: a program that runs when
    /// notes are saved can open the file at any later time. Saved, because the
    /// export can be retried after a relaunch. Never goes back.
    var notesFileInUse: Bool? // swiftlint:disable:this discouraged_optional_boolean
    /// Why the meeting notes could not be generated, when they could not. Nil
    /// when they were generated, were not asked for, or for snapshots written
    /// before this field existed.
    var notesFailure: MeetingNotesFailure?
    // A job whose meeting notes are made from its transcript, and only those
    // (a notes retry, or Generate Meeting Notes from Transcript): `runPipeline`
    // sends it to `generateNotesOnly`. On the job rather
    // than in the queue's memory, so a retry still waiting at a quit does not
    // become a full run after the relaunch. Optional like `autoSkipNaming`.
    // swiftlint:disable:next discouraged_optional_boolean
    var generatesNotesOnly: Bool?
    /// The speaker names the notes are to be tagged with, in their frontmatter
    /// and in Notion, kept from before the model is asked until the notes are
    /// saved: a retry and a run resumed after a crash have no other source for
    /// them. Nil once the notes are saved.
    var notesSpeakerNames: [String]? // swiftlint:disable:this discouraged_optional_collection
    /// An answer that is not known to be finished. See `LeaveOutAnswer`.
    package internal(set) var leaveOutAnswer: LeaveOutAnswer?
    /// True once the saved transcript is without the voices the user left out.
    var voicesLeftOut: Bool? // swiftlint:disable:this discouraged_optional_boolean
    /// The name notes from a picked transcript are saved under: the file's own,
    /// or `<name>_notes_2` and up for notes made again.
    /// Kept apart from `namingSlug`, which names the speaker-naming sidecars
    /// and is what removing a job deletes by, so a picked transcript that
    /// shares a waiting meeting's name cannot take that meeting's data along.
    var notesBasename: String?
    /// The Notion page this job created, kept so a retry updates that page
    /// instead of creating a duplicate. Optional so snapshots written before
    /// this field existed still decode.
    private(set) var notionPageID: String?
    private(set) var notionPageURL: URL?
    /// The database the page belongs to. A retry against a different database
    /// must not update a page in the old one.
    private(set) var notionDatabaseID: String?
    /// Optional for compatibility with snapshots written before export status
    /// was tracked independently from the page ID and URL.
    package private(set) var notionExportStatus: NotionExportStatus?
    /// Structured names retained for export-only retries; never reparse the
    /// rendered transcript to recover tags.
    private(set) var notionExportSpeakerNames: [String]? // swiftlint:disable:this discouraged_optional_collection
    /// Only set while an export is running. An older protocol on disk during a
    /// re-export must not pass for this run's output.
    private(set) var notionExportBackupSaved: Bool? // swiftlint:disable:this discouraged_optional_boolean
    /// This run's notes are saved, and their Notion export has not begun yet.
    var notesAwaitExport: Bool? // swiftlint:disable:this discouraged_optional_boolean
    package internal(set) var namingSlug: String?
    /// The moves of a rename to the AI title, from before the first one until
    /// the job names the files by their new names. A job restored with them
    /// was interrupted in between (`takeBackUnfinishedRename`).
    var unfinishedRename: [ArtifactRenamePlan.Move]? // swiftlint:disable:this discouraged_optional_collection
    // Output policy captured when this job enters the queue. Optional so
    // snapshots saved before transcript-output options existed still decode.
    // Nil falls back to the queue's legacy-compatible defaults.
    // swiftlint:disable:next discouraged_optional_boolean
    var includeFullTranscriptInProtocol: Bool?
    // See `includeFullTranscriptInProtocol`.
    // swiftlint:disable:next discouraged_optional_boolean
    var saveRawTranscriptSeparately: Bool?
    // See `includeFullTranscriptInProtocol`.
    // swiftlint:disable:next discouraged_optional_boolean
    var useAITitleForFilenames: Bool?
    // See `includeFullTranscriptInProtocol`.
    // swiftlint:disable:next discouraged_optional_boolean
    var addFrontmatterToNotes: Bool?
    /// Whether the saved notes start with a block the app wrote. The setting
    /// alone does not say: with no key known there is no block.
    var notesHaveFrontmatter: Bool? // swiftlint:disable:this discouraged_optional_boolean
    /// The template this job's meeting notes are made from, captured by name
    /// when the job enters the queue; the file's text is read only when the
    /// notes are generated. Nil for a job from a snapshot written before
    /// templates, which uses the current default. A retry keeps it: it is the
    /// user's choice, not something the failed run concluded.
    var protocolTemplate: ProtocolTemplateID?
    /// Diarizer mode that produced the *current* `speakerNamingDataByJob`
    /// entry. Set by `PipelineQueue` after diarisation completes (in the
    /// initial pipeline run and after `lateDiarization`). Used by the
    /// re-run UI in `SpeakerNamingView` to initialise the mode picker to
    /// the mode that was actually used, not the current global setting
    /// (which the user may have changed after recording).
    /// `nil` for legacy jobs persisted before this field existed —
    /// callers fall back to the current global setting.
    var usedDiarizerMode: DiarizerMode?

    // When true, the pipeline accepts the auto-assigned speaker names instead of
    // parking at .speakerNamingPending for an interactive client. Set by the
    // headless blocking-transcribe API path so a multi-speaker job still
    // completes on its own.
    //
    // Optional (not Bool) so a legacy snapshot missing this key decodes as nil:
    // synthesized Codable throws on a missing non-optional key. nil and false
    // both mean "keep the interactive pause", so callers read `== true`.
    // swiftlint:disable:next discouraged_optional_boolean
    var autoSkipNaming: Bool?

    /// The automation API's upload this job was made from, set only by
    /// `PipelineController.enqueueUpload`. A job with one owns its audio file:
    /// the queue deletes the file once the job no longer reads it
    /// (`PipelineQueue.deleteUploadIfUnused`). Nil for every other job,
    /// imported by path or recorded, whose file is the user's and is never
    /// deleted, wherever it sits; and for a job from a snapshot written before
    /// the field existed, which decodes it as nil.
    var uploadID: String?

    /// The output directory this job's naming sidecars were written under last,
    /// captured when they were written.
    ///
    /// A queue's `outputDir` is the *current* setting. Repointing the output
    /// folder would otherwise make the snapshot restore clean up the new folder
    /// while the files sit in the old one, and the job that names them is
    /// discarded in the same breath, so nothing could ever find them again.
    ///
    /// `nil` for legacy snapshots and for jobs that never wrote sidecars;
    /// callers fall back to the current output directory, which is what the
    /// code did before this field existed.
    ///
    /// Settable only from inside this file, for the same reason as the audio
    /// paths above: `recordSidecarOutputDir` below is the single writer, and it
    /// is what keeps this field and `previousSidecarOutputDirs` from naming the
    /// same folder twice or losing one.
    private(set) var sidecarOutputDir: URL?

    /// Folders an earlier write recorded and that may still hold this job's
    /// sidecars, oldest first. Cleanup visits these as well as the current one.
    ///
    /// A job writes sidecars at two moments under one output root each: the
    /// naming data when it is saved, the audio tracks only in stage 3. The root
    /// is a `let` on the queue, so the two differ only across a rebuild or a
    /// restart, which a restored job runs into after the output folder setting
    /// has moved. One URL cannot name both roots, and overwriting it was the
    /// defect: whichever folder it then named, the other one's files had no
    /// reference left, and nothing sweeps an output folder for orphans.
    ///
    /// Carrying the earlier root makes the record over-complete rather than
    /// wrong, which is the safe direction when every reader is a cleanup:
    /// deleting in a folder that holds nothing is a no-op. Deleting the old
    /// root's files eagerly instead would take away the audio a live job can
    /// still be re-diarized from, so removal stays where it already was.
    ///
    /// Kept as a separate field rather than folding `sidecarOutputDir` into a
    /// list, because the old key is what shipped snapshots carry: a renamed key
    /// would decode as nil without throwing and silently reinstate the bug this
    /// field exists to prevent, and reusing the name with a new type would make
    /// one legacy job throw and drop the whole restored queue.
    private(set) var previousSidecarOutputDirs: [URL]? // swiftlint:disable:this discouraged_optional_collection

    /// Every folder this job's sidecars may sit in, newest last.
    var sidecarOutputDirs: [URL] {
        (previousSidecarOutputDirs ?? []) + [sidecarOutputDir].compactMap(\.self)
    }

    /// Every folder this job's sidecars may sit in, oldest first, falling back
    /// to `current` for a job that recorded none.
    ///
    /// The one place that answers it, because the queue asks for the cleanup's
    /// list, the queue's readers ask for the same list reversed, and the naming
    /// session asks for the newest alone. Three spellings of one rule is what
    /// the field's accessor was introduced to end.
    func sidecarDirs(orCurrent current: URL?) -> [URL] {
        let recorded = sidecarOutputDirs
        return recorded.isEmpty ? [current].compactMap(\.self) : recorded
    }

    /// The folders without which a snapshot restore gives this job up: a job
    /// waiting for names is finished without its naming data, a failed one is
    /// discarded without its audio. Not one the user left voices out of, which
    /// needs none. An upload's file may be gone on purpose.
    package var foldersNeededByRestore: [URL] {
        switch state {
        case .speakerNamingPending: sidecarOutputDirs
        case .error where uploadID == nil && !hasVoicesLeftOut: [mixPath?.deletingLastPathComponent()].compactMap(\.self)
        default: []
        }
    }

    /// Record that sidecars were written under `dir`, keeping any folder a
    /// previous write recorded.
    ///
    /// The single writer for both fields, so no two call sites that record a
    /// folder can come to disagree about what happens to the old one.
    ///
    /// Identity by `standardizedFileURL.path`, as everywhere else a path is
    /// compared here. That folds `.` and `..` segments and a trailing slash,
    /// and nothing else: it resolves no symlinks and no case, so `/tmp/x` and
    /// `/private/tmp/x` still count as two folders. Carrying one folder twice
    /// costs a duplicate entry and a second pass of missing unlinks, not
    /// correctness, which is why this stays on the house spelling rather than
    /// taking on `resolvingSymlinksInPath`.
    ///
    /// Newest last, which is what reading the list from the end relies on.
    mutating func recordSidecarOutputDir(_ dir: URL) {
        let key = dir.standardizedFileURL.path
        let currentKey = sidecarOutputDir?.standardizedFileURL.path
        guard currentKey != key else { return }
        // Both keys drop out of the list and the folder being replaced is then
        // appended, so it lands at the newest end even if a decoded state
        // already held it somewhere older. Filtering alone would leave it where
        // it was and make the read order claim the wrong folder was written
        // last; this runs with no current folder too, so the no-duplicates
        // invariant holds for any decoded state rather than only for states
        // this writer produced.
        var previous = (previousSidecarOutputDirs ?? []).filter { folder in
            let path = folder.standardizedFileURL.path
            return path != key && path != currentKey
        }
        if let current = sidecarOutputDir { previous.append(current) }
        previousSidecarOutputDirs = previous.isEmpty ? nil : previous
        sidecarOutputDir = dir
    }

    /// When the job first entered `.speakerNamingPending` in this run, or nil
    /// if it has not since this field existed. Read through
    /// `namingDeadlineStart`. Optional so older snapshots decode, and an older
    /// build reading a newer snapshot ignores the key.
    var namingStartedAt: Date?

    package init(
        meetingTitle: String,
        appName: String,
        mixPath: URL?,
        appPath: URL?,
        micPath: URL?,
        micDelay: TimeInterval,
        titleOrigin: MeetingTitleOrigin = .placeholder,
        micMuteIntervals: [MicMuteInterval] = [],
        participants: [String] = [],
        meetingStartTime: Date? = nil,
        capture: CaptureWindow? = nil,
        autoSkipNaming: Bool = false,
        uploadID: String? = nil,
        // swiftlint:disable:next discouraged_optional_boolean
        includeFullTranscriptInProtocol: Bool? = nil,
        // swiftlint:disable:next discouraged_optional_boolean
        saveRawTranscriptSeparately: Bool? = nil,
        // swiftlint:disable:next discouraged_optional_boolean
        useAITitleForFilenames: Bool? = nil,
        // swiftlint:disable:next discouraged_optional_boolean
        addFrontmatterToNotes: Bool? = nil,
        protocolTemplate: ProtocolTemplateID? = nil,
    ) {
        self.id = UUID()
        self.meetingTitle = meetingTitle
        self.titleOrigin = titleOrigin
        self.appName = appName
        self.mixPath = mixPath
        self.appPath = appPath
        self.micPath = micPath
        self.micDelay = micDelay
        self.micMuteIntervals = micMuteIntervals.sanitized
        self.participants = participants
        self.enqueuedAt = Date()
        self.meetingStartTime = meetingStartTime
        self.capture = capture
        self.state = .waiting
        self.error = nil
        self.warnings = []
        self.echo = nil
        self.transcriptPath = nil
        self.protocolPath = nil
        self.namingSlug = nil
        self.includeFullTranscriptInProtocol = includeFullTranscriptInProtocol
        self.saveRawTranscriptSeparately = saveRawTranscriptSeparately
        self.useAITitleForFilenames = useAITitleForFilenames
        self.addFrontmatterToNotes = addFrontmatterToNotes
        self.protocolTemplate = protocolTemplate
        self.usedDiarizerMode = nil
        self.autoSkipNaming = autoSkipNaming
        self.uploadID = uploadID
    }

    /// The muted stretches as the transcript times them: `mergeDualSourceSegments`
    /// moves everything from the mic track by `micDelay`.
    var micMuteSpansOnTranscript: [MicMuteInterval] {
        (micMuteIntervals ?? []).shifted(by: micDelay)
    }

    /// When the stale-naming cleanup starts counting for this job: when it
    /// entered the naming dialog. `enqueuedAt` is only the fallback for jobs
    /// restored from a snapshot written before that was recorded. Measured
    /// from `enqueuedAt`, a job that waited long in the queue, or was retried
    /// days after it first ran, was stale the moment it reached the dialog,
    /// and `enqueuedAt` cannot move because the output basename is anchored on
    /// it.
    var namingDeadlineStart: Date {
        namingStartedAt ?? enqueuedAt
    }

    /// Every path that ends the job calls this before the job is saved or
    /// recorded as finished. The first time stays until `prepareForRetry`.
    mutating func recordFinishTime() {
        guard finishedAt == nil else { return }
        finishedAt = Date().ISO8601Format(.init(includingFractionalSeconds: true))
    }

    /// Drop what the failed run concluded, before the job is queued again.
    ///
    /// The error, the warnings, the two per-run verdicts, the diarizer mode and
    /// the naming start all describe the run that failed; the retry sets them
    /// again from its own run, and a leftover one would describe a recording
    /// the retry never saw that way. The paths stay: the audio is the input
    /// the retry needs, and the slug and transcript path name files the retry
    /// overwrites under the same basename. So does the meeting-notes template,
    /// which the user chose rather than the run.
    mutating func prepareForRetry() {
        error = nil
        finishedAt = nil
        warnings = []
        trackViability = nil
        echo = nil
        transcriptHasSpeakers = nil
        usedDiarizerMode = nil
        namingStartedAt = nil
        // The recorded folders deliberately survive a retry. The retry deletes
        // the sidecars in each of them first, so the record is usually a list
        // of folders that hold nothing, and carrying it costs a dead entry per
        // distinct folder the job has used. Clearing it would be cheaper and is
        // wrong: that deletion is best effort, and a folder that was read-only,
        // unmounted or out of reach of the sandbox keeps its files while the
        // deletion only logs. Dropping the record then orphans exactly the
        // files this field exists to keep findable.
    }
}
