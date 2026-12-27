import Audio
import Foundation

/// Which recordings a compaction run works on and what it does with each
/// track. Pure: the entries, the held paths, the settings, the clock and every
/// file fact are passed in, so each rule can be pinned on its own.
///
/// Only entries of `RecordingRetentionRegistry` are ever looked at, never a
/// folder's contents: imports, record-only output, recordings from before the
/// registry existed, recordings of jobs cancelled before their audio reached
/// the output folder (that relocation never registers) and files renamed by
/// hand are out of reach by construction, as for retention. A job cancelled
/// after its audio was moved is listed, and its recording is converted.
package enum RecordingCompactionPlan {
    /// Which entries a run takes.
    package enum Request: Sendable, Equatable {
        /// Entries marked as owed `kind` when their job finished. The
        /// automatic runs (after `.done`, at launch) ask for these.
        case awaiting(CompactionKind)
        /// Every entry that still lists a WAV track, marked or not: the
        /// "Compress Existing Recordings" action. A marked entry with no WAV
        /// left is taken too, so its mark is cleared. Same selection rules
        /// and the same per-track sequence as the automatic runs.
        case everyEntry

        /// Whether the user asked for this run. Such a run works with the
        /// FLAC setting off, and switching the setting does not stop it.
        package var isExplicit: Bool {
            self == .everyEntry
        }

        /// The kind of work this request does, and the mark a finished entry
        /// loses: the explicit run converts what an automatic one owed as well.
        var kind: CompactionKind {
            switch self {
            case let .awaiting(kind): kind
            case .everyEntry: .flac
            }
        }
    }

    /// The order the automatic runs (after `.done`, at launch) do the work
    /// in: in a run that owes both for an entry, the mix part comes first,
    /// so the proof reads the files as they are.
    package static let automaticRequests: [Request] = [.awaiting(.mixDrop), .awaiting(.flac)]

    /// The order queued requests run in: `automaticRequests`, with the user's
    /// run right before the automatic FLAC pass it covers, so the mix part
    /// still runs before any encode. The automatic FLAC request keeps its own
    /// pass after the user's run (which then finds nothing marked), so
    /// cancelling the user's run never loses it.
    static let passOrder: [Request] = [.awaiting(.mixDrop), .everyEntry, .awaiting(.flac)]

    /// Two queued request lists as one: every request of either, each once,
    /// in `passOrder` (so the mix part still comes first), which lists every
    /// request there is.
    static func joined(_ first: [Request], _ second: [Request]) -> [Request] {
        passOrder.filter { first.contains($0) || second.contains($0) }
    }

    /// The requests of the next pass, taken off the front of `requests`: the
    /// user's run on its own, so cancelling it stops nothing an automatic
    /// request owes, or the automatic ones up to it, together, as one run.
    static func nextPass(from requests: inout [Request]) -> [Request] {
        guard let first = requests.first else { return [] }
        let count = first.isExplicit ? 1 : requests.prefix { !$0.isExplicit }.count
        defer { requests.removeFirst(count) }
        return Array(requests.prefix(count))
    }

    /// Why a whole entry is not worked on in this run. None of these clears
    /// the entry's mark: each can change before the next run.
    package enum EntrySkip: String, CaseIterable, Sendable {
        /// The request does not cover it (not marked for this kind).
        case notAwaiting
        /// The explicit run: nothing is left as WAV (already FLAC, or the
        /// tracks are gone) and no mark is left to clear.
        case noWAVTrack
        /// A job that is not done holds one of its paths.
        case inUse
        /// Recorded under another output folder than the one this run works in.
        case otherRoot
        /// Its output folder is not there (an unplugged drive, a deleted folder).
        case rootMissing
        /// Retention deletes it on its next pass.
        case due
    }

    /// One entry to work on: the WAV tracks it lists directly in its root's
    /// `recordings` folder, in the order listed.
    struct Candidate: Equatable {
        let jobID: UUID
        let root: URL
        let tracks: [URL]
    }

    struct Selection: Equatable {
        var candidates: [Candidate] = []
        var skipped: [EntrySkip: Int] = [:]
        /// Listed WAV tracks of candidates that are not directly in the
        /// recordings folder, and so are never touched.
        var outsideFolder = 0

        /// Recordings with at least one WAV track the run can work on, the
        /// number Settings shows before the explicit run.
        var compressibleCount: Int {
            candidates.count { !$0.tracks.isEmpty }
        }
    }

    /// What the selection may ask about the world besides the entries.
    struct World {
        /// The output folder the run works in.
        let outputRoot: URL
        let now: Date
        /// The settings retention acts on, so an entry about to be deleted
        /// is not converted first.
        let retention: RecordingRetentionSettings
        /// The paths unfinished jobs hold, whether the root exists, and the
        /// containment checks, as retention reads them.
        let environment: RecordingRetentionPolicy.Environment
    }

    static func select(_ entries: [RetainedRecording], request: Request, in world: World) -> Selection {
        var selection = Selection()
        for entry in entries {
            if let skip = entrySkip(entry, request: request, in: world) {
                selection.skipped[skip, default: 0] += 1
                continue
            }
            let wavTracks = entry.paths.filter(isWAVTrack)
            let inside = wavTracks.filter { track in
                RecordingRetentionPolicy.isInRecordingsFolder(track, of: entry.root, in: world.environment)
            }
            selection.outsideFolder += wavTracks.count - inside.count
            selection.candidates.append(Candidate(jobID: entry.jobID, root: entry.root, tracks: inside))
        }
        return selection
    }

    /// Whether `entry` still lists a WAV track, the user's run's reach.
    static func listsWAVTrack(_ entry: RetainedRecording) -> Bool {
        entry.paths.contains(where: isWAVTrack)
    }

    /// Checked in this order, the cheapest and the least file-dependent first.
    private static func entrySkip(_ entry: RetainedRecording, request: Request, in world: World) -> EntrySkip? {
        switch request {
        case let .awaiting(kind):
            guard entry.awaiting.contains(kind) else { return .notAwaiting }

        case .everyEntry:
            guard listsWAVTrack(entry) || entry.awaiting.contains(.flac) else { return .noWAVTrack }
        }
        if RecordingRetentionPolicy.isInUse(entry, excludedPaths: world.environment.excludedPaths) { return .inUse }
        if RecordingRetentionPolicy.pathKey(entry.root) != RecordingRetentionPolicy.pathKey(world.outputRoot) {
            return .otherRoot
        }
        if !world.environment.fileExists(entry.root) { return .rootMissing }
        if RecordingRetentionPolicy.isDue(entry, now: world.now, settings: world.retention) { return .due }
        return nil
    }

    /// A track as recorded: `_mix.wav`, `_app.wav` or `_mic.wav`. The
    /// recording sidecar and a track already compressed are not.
    static func isWAVTrack(_ url: URL) -> Bool {
        RecordingFileSuffix.stripSuffix(from: url.lastPathComponent) != nil
    }

    // MARK: - Per track

    /// What the file system says about one listed WAV track and its
    /// compressed name, read off the main actor before anything is written.
    struct TrackFacts: Equatable, Sendable {
        enum Source: Equatable, Sendable {
            /// A regular file, with what the commit checks again before the
            /// copy takes its place.
            case regular(Stamp)
            /// Not there (`ENOENT`): deleted by hand, or moved by a rename.
            case missing
            /// A folder, a link or anything else that is not the recording.
            case notRegular
            /// Could not be looked at for another reason (a permission
            /// error, a stalled mount): not taken for gone.
            case unreadable
        }

        /// Size and modification time: a source that changed while the copy
        /// was made is not the source the copy was compared with.
        struct Stamp: Equatable, Sendable {
            let size: Int64
            let modified: Date
        }

        var source: Source
        /// The file is in iCloud Drive or another File Provider and its
        /// content is not on this Mac; reading it would download it or fail.
        var evicted = false
        /// Free bytes on the volume, nil when that could not be read.
        var freeBytes: Int64?
        var destinationExists = false
    }

    /// Which file a path names, taken of the partial right after it was
    /// verified and compared again in the commit, so a copy replaced in
    /// between is never given a track name.
    struct FileIdentity: Equatable, Sendable {
        let device: Int64
        let inode: UInt64
        let size: Int64
    }

    /// Why one track is not converted in this run.
    package enum TrackSkip: String, CaseIterable, Sendable {
        case notRegularFile
        case evicted
        case lowSpace
        /// A file the entry does not list holds the compressed name. Never
        /// overwritten: it may be the user's.
        case destinationTaken
        // Outcomes of the attempt itself:
        case unreadable
        case notIntegerPCM
        /// The header's length does not account for the file's size.
        case lengthMismatch
        case mismatch
        case notNativeFLAC
        case syncFailed
        case writeFailed
        /// The recording changed while the copy was made (renamed, taken by
        /// a job, re-recorded, the copy replaced, or the registry could not
        /// be written).
        case recheckFailed
        case cancelled

        /// Whether trying again later cannot help, so the entry's mark may go.
        /// A file that stays what it is (not integer PCM, a header that
        /// disagrees with its size, a link, a copy that does not match) would
        /// fail the same way on every launch. A failed sync is not among
        /// them: an `open` or `fsync` error can pass.
        var isPermanent: Bool {
            switch self {
            case .notRegularFile, .destinationTaken, .notIntegerPCM, .lengthMismatch, .mismatch, .notNativeFLAC: true
            case .evicted, .lowSpace, .unreadable, .syncFailed, .writeFailed, .recheckFailed, .cancelled: false
            }
        }

        init(_ failure: KeptRecordingCompressor.Failure) {
            switch failure {
            case .notIntegerPCM: self = .notIntegerPCM
            case .lengthDisagreesWithFileSize: self = .lengthMismatch
            case .mismatch: self = .mismatch
            case .notNativeFLAC: self = .notNativeFLAC
            case .syncFailed: self = .syncFailed
            }
        }
    }

    enum TrackAction: Equatable {
        /// Make the copy and commit it.
        case encode
        /// A run cut off after the rename left both listed: check the copy
        /// against the source, then remove the source.
        case resume
        /// The source is gone and its copy is listed: forget the source.
        case forgetSource
        /// Nothing to do with a source that is gone and has no listed copy.
        case nothingToDo
        case skip(TrackSkip)
    }

    /// Room the copy needs beyond the size of its source: a FLAC copy of
    /// noise can come out a little larger than its WAV.
    static let spaceMargin: Int64 = 64 * 1024 * 1024

    static func action(for facts: TrackFacts, destinationListed: Bool) -> TrackAction {
        switch facts.source {
        case .missing:
            return destinationListed && facts.destinationExists ? .forgetSource : .nothingToDo

        case .notRegular:
            return .skip(.notRegularFile)

        case .unreadable:
            return .skip(.unreadable)

        case let .regular(stamp):
            if facts.evicted { return .skip(.evicted) }
            if facts.destinationExists {
                return destinationListed ? .resume : .skip(.destinationTaken)
            }
            if let free = facts.freeBytes, free < stamp.size + spaceMargin { return .skip(.lowSpace) }
            return .encode
        }
    }
}

/// What one compaction run did, for the line it logs and for `/state`.
/// Counts and reason names only: a path or file name carries the meeting title.
package struct RecordingCompactionSummary: Equatable {
    /// Why a run the user asked for did not look at any entry.
    package enum NotRun: String, Equatable {
        /// The probe found that this Mac cannot write FLAC.
        case noFLAC
        /// The probe is still running, or failed for a reason that says
        /// nothing about the codec.
        case flacNotConfirmed
        /// The output folder's security scope could not be opened.
        case outputFolderNotOpened
        /// The chosen output folder cannot be reached, and the default folder
        /// standing in for it is left as it is.
        case outputFolderAway
        /// Before a queue is built, the saved queue could not be read, so
        /// which tracks a job still needs is not known.
        case queueStateUnreadable

        /// Why the probe's answer stops a run; nil once it found FLAC.
        init?(_ codec: KeptRecordingCodecStatus) {
            switch codec {
            case .available: return nil
            case .unknown: self = .flacNotConfirmed
            case .unavailable: self = .noFLAC
            }
        }
    }

    /// The user asked for this run ("Compress Existing Recordings").
    var explicit = false
    var entries = 0
    package internal(set) var compressed = 0
    /// What the converted tracks freed: each WAV's size less its copy's.
    package internal(set) var bytesSaved: Int64 = 0
    /// Stopped by a cancel before it was through.
    package internal(set) var cancelled = false
    package internal(set) var notRun: NotRun?
    /// Copies a cut-off run had committed, checked and finished now.
    package internal(set) var resumed = 0
    /// Listed WAVs a cut-off run had removed but not yet forgotten.
    var forgotten = 0
    var marksCleared = 0
    var sweptPartials = 0
    var outsideFolder = 0
    package internal(set) var registryNotSaved = false
    package internal(set) var skippedEntries: [RecordingCompactionPlan.EntrySkip: Int] = [:]
    package internal(set) var skippedTracks: [RecordingCompactionPlan.TrackSkip: Int] = [:]
    /// The mix-drop part ("Keep combined recording" off): entries looked at,
    /// mixes removed after their proof, listed mixes found gone and
    /// forgotten, and why the others were kept.
    var mixEntries = 0
    var mixesRemoved = 0
    var mixesForgotten = 0
    var mixSkippedEntries: [RecordingCompactionPlan.EntrySkip: Int] = [:]
    var mixesKept: [KeptMixPolicy.Skip: Int] = [:]

    var logLine: String {
        guard !registryNotSaved else { return "Compaction run: registry not saved, nothing done" }
        var line = "Compaction run\(explicit ? " (every entry)" : ""): entries \(entries), compressed \(compressed), "
            + "resumed \(resumed), forgotten \(forgotten), marks cleared \(marksCleared), swept partials \(sweptPartials)"
        if bytesSaved != 0 { line += ", bytes saved \(bytesSaved)" }
        if cancelled { line += ", cancelled" }
        if outsideFolder > 0 { line += ", outside folder \(outsideFolder)" }
        line += Self.counts(skippedEntries, as: "entries skipped") + Self.counts(skippedTracks, as: "tracks skipped")
        if mixEntries > 0 || !mixSkippedEntries.isEmpty {
            line += "; mixes: entries \(mixEntries), removed \(mixesRemoved), forgotten \(mixesForgotten)"
                + Self.counts(mixSkippedEntries, as: "entries skipped") + Self.counts(mixesKept, as: "kept")
        }
        return line
    }

    /// `, <label> (<reason> <count>, ...)` in the order the reasons are
    /// declared, or nothing when none was counted.
    private static func counts<Reason: CaseIterable & RawRepresentable<String> & Hashable>(
        _ counts: [Reason: Int], as label: String,
    ) -> String {
        let parts = Reason.allCases.compactMap { reason in counts[reason].map { "\(reason.rawValue) \($0)" } }
        return parts.isEmpty ? "" : ", \(label) (\(parts.joined(separator: ", ")))"
    }
}

/// How far a run is, in WAV tracks attempted out of those its selection
/// found. A rename the run follows can add tracks, so `done` stops at `total`.
package struct RecordingCompactionProgress: Equatable {
    package private(set) var done = 0
    package let total: Int

    mutating func advance() {
        done = min(done + 1, total)
    }
}
