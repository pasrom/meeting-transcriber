import Audio
@preconcurrency import AVFoundation
import Core
import Foundation
import os.log

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "RecordingCompaction")

/// Whether a compaction run may try to remove the combined recording
/// (`_mix`) of a finished two-track recording, with "Keep combined
/// recording" off (`AppSettings.keepCombinedRecording`).
///
/// Pure: the entry, the file checks and the sidecar it read are passed in.
/// The mix is only ever removed after `KeptMixProof` rebuilt it from the two
/// tracks and the sidecar's mic delay and found it equal; this decides only
/// whether that proof is worth running. Every answer but `attempt` keeps the
/// mix.
enum KeptMixPolicy {
    /// The four files a proof reads and the commit removes one of.
    struct Files: Equatable {
        let mix: URL
        let app: URL
        let mic: URL
        let sidecar: URL

        var all: [URL] {
            [mix, app, mic, sidecar]
        }
    }

    /// Why a mix is kept in this run.
    enum Skip: String, CaseIterable, Sendable, Error {
        /// The entry lists no app and mic pair: a single-track recording,
        /// whose mix is its only playable file.
        case singleTrack
        /// The entry lists no mix (one already removed).
        case noMix
        /// Two mixes, two app or two mic tracks, or two sidecars, are listed:
        /// a FLAC conversion cut off between its rename and its unlink. Its
        /// mark stays only while a FLAC part will take the entry
        /// (`RecordingCompaction.flacWillTake`), which resolves the pair.
        case ambiguous
        /// No recording sidecar is listed: no recorded delay to rebuild with.
        case noSidecar
        /// The sidecar cannot be read, or names no app and mic track.
        case sidecarUnreadable
        /// The tracks and the sidecar are not of one recording (stems differ).
        case stemsDiffer
        /// A file is not directly in the root's `recordings` folder.
        case outsideFolder
        /// A track or the sidecar is gone: the mix may be the only copy.
        case trackMissing
        /// A file is a link, a folder or anything else but a regular file.
        case notRegularFile
        /// A track, the mix or the sidecar is a regular file of no bytes.
        case emptyFile
        /// A file's content is not on this Mac (iCloud Drive, File Provider).
        case evicted
        /// A file could not be looked at for a reason that may pass.
        case unreadable
        /// No room in the temporary folder for the rebuilt mix.
        case lowSpace
        /// The rebuild differs from the stored mix.
        case mismatch
        /// A track or the mix does not open as audio.
        case undecodable
        /// The rebuild could not be made (its folder, its write, a read that
        /// failed part way): the environment, which may change.
        case rebuildFailed
        /// A job took a file into use, a file changed, or the entry changed
        /// while the proof ran.
        case recheckFailed
        /// The mix could not be removed.
        case unlinkFailed
        case cancelled

        /// Whether a later run cannot do better, so the entry's mark may go.
        /// A track or mix that does not open as audio is permanent (it would
        /// be loaded again on every launch for nothing); a rebuild the
        /// environment stopped is not.
        var isPermanent: Bool {
            switch self {
            case .singleTrack, .noMix, .noSidecar, .sidecarUnreadable, .stemsDiffer, .outsideFolder,
                 .trackMissing, .notRegularFile, .emptyFile, .mismatch, .undecodable: true

            case .ambiguous, .evicted, .unreadable, .lowSpace, .rebuildFailed, .recheckFailed, .unlinkFailed, .cancelled: false
            }
        }
    }

    enum Decision: Equatable {
        /// Run the proof on these files with this delay.
        case attempt(Files, micDelay: TimeInterval)
        case skip(Skip)
    }

    /// The listed files of `paths`: exactly one mix, one app and one mic
    /// track (in any kept container) and one recording sidecar, all of one
    /// stem and all directly in `root`'s `recordings` folder.
    static func files(
        of paths: [URL], root: URL, environment: RecordingRetentionPolicy.Environment,
    ) -> Result<Files, Skip> {
        var tracks: [String: [URL]] = [:]
        var sidecars: [URL] = []
        for path in paths {
            if RecordingRetentionPolicy.isRecordingSidecar(path) {
                sidecars.append(path)
            } else if let track = RecordingFileSuffix.keptTrack(of: path.lastPathComponent) {
                tracks[track.suffix, default: []].append(path)
            }
        }
        let mixes = tracks[RecordingFileSuffix.mix] ?? []
        let apps = tracks[RecordingFileSuffix.app] ?? []
        let mics = tracks[RecordingFileSuffix.mic] ?? []
        if [mixes, apps, mics].contains(where: { $0.count > 1 }) || sidecars.count > 1 { return .failure(.ambiguous) }
        guard let mix = mixes.first else { return .failure(.noMix) }
        guard let app = apps.first, let mic = mics.first else { return .failure(.singleTrack) }
        guard let sidecar = sidecars.first else { return .failure(.noSidecar) }
        let stems = Set([mix, app, mic].compactMap { RecordingFileSuffix.keptTrack(of: $0.lastPathComponent)?.stem })
        let sidecarStem = String(sidecar.lastPathComponent.dropLast(RecordingSidecar.recordingFilenameSuffix.count))
        guard stems == [sidecarStem] else { return .failure(.stemsDiffer) }
        let files = Files(mix: mix, app: app, mic: mic, sidecar: sidecar)
        guard files.all.allSatisfy({ RecordingRetentionPolicy.isInRecordingsFolder($0, of: root, in: environment) }) else {
            return .failure(.outsideFolder)
        }
        return .success(files)
    }

    /// Whether the proof may run for these files: `sidecar` is the one the
    /// entry lists, as read now (nil when it could not be), and must name an
    /// app and a mic track, so its delay is the one the mix was built with.
    /// The file facts (present, regular, on this Mac) are checked separately,
    /// off the main actor.
    static func decide(_ files: Result<Files, Skip>, sidecar: RecordingSidecar?) -> Decision {
        switch files {
        case let .failure(skip):
            return .skip(skip)

        case let .success(files):
            guard let sidecar, sidecar.files.app != nil, sidecar.files.mic != nil,
                  let micDelay = sidecar.usableMicDelay(app: files.app, mic: files.mic) else { return .skip(.sidecarUnreadable) }
            return .attempt(files, micDelay: micDelay)
        }
    }

    /// What the file facts of the four files say, before the proof: nil
    /// when every one is a regular file whose content is here.
    static func skip(for facts: [RecordingCompactionPlan.TrackFacts]) -> Skip? {
        for fact in facts {
            switch fact.source {
            case .missing:
                return .trackMissing

            case .notRegular:
                return .notRegularFile

            case .unreadable:
                return .unreadable

            case let .regular(stamp):
                if fact.evicted { return .evicted }
                // Not audio, and not one that vanished meanwhile (that
                // opens as the unspecified error, which is retried).
                if stamp.size == 0 { return .emptyFile }
            }
        }
        return nil
    }
}

/// The rebuild proof: the mix a two-track recording keeps is removed only
/// when `AudioMixer.mix`, given its two tracks and its sidecar's mic delay,
/// writes exactly the same audio again.
enum KeptMixProof {
    enum Failure: Error, Equatable {
        /// The temporary folder's volume has no room for the rebuild.
        case lowSpace
        /// A track or the mix is not audio Core Audio can read: it does not
        /// open, or stops part way, with a format error.
        case undecodable
    }

    /// The Core Audio codes that say a file's content is not audio it can
    /// read, which no later run changes: the codec probe's format codes,
    /// `'dta?'` (a header that promises audio the file does not hold, as a
    /// truncated WAV gives), `'chk?'` and `'pck?'`. Measured on macOS 27 for
    /// `AVAudioFile(forReading:)`: a 4096-byte file of noise throws `'typ?'`,
    /// a truncated WAV header `'dta?'`; a file without read permission
    /// throws -54 and an empty file, a missing one or a folder the
    /// unspecified `'wht?'`, none of which is in this set.
    static let contentErrorCodes: Set<Int> = KeptRecordingCodecProbe.formatErrorCodes.union([
        1_685_348_671, // 'dta?'
        1_667_787_583, // 'chk?'
        1_885_563_711, // 'pck?'
    ])

    /// `Failure.undecodable` for an error that says the content is not
    /// readable audio; any other error as it is. Besides the codes above,
    /// `eofErr` from a read before the file's stated length: measured on
    /// macOS 27, a FLAC file with bytes flipped part way stops decoding there
    /// with it, which the compare of a FLAC mix meets as an error. (The
    /// track loader takes it as the end and loads short, which the compare
    /// then finds as a mismatch; a WAV with flipped samples reads through
    /// and is a mismatch too.)
    static func classified(_ error: any Error) -> any Error {
        let nsError = error as NSError
        let content = nsError.domain == "com.apple.coreaudio.avfaudio" && contentErrorCodes.contains(nsError.code)
            || nsError.domain == NSOSStatusErrorDomain && nsError.code == Int(eofErr)
        guard content else { return error }
        logger.info("Mix proof: a file is not readable audio (\(nsError.domain, privacy: .public) \(nsError.code, privacy: .public))")
        return Failure.undecodable
    }

    /// Rebuild the mix of `app` and `mic` with `micDelay` into a new file in
    /// `folder`, compare it with `mix` by decoded integer samples, length,
    /// rate and channel count (`KeptRecordingCompressor.verify`, so a mix kept
    /// as FLAC compares the same as its WAV), and remove the rebuild. Returns
    /// normally only when they are equal; throws
    /// `KeptRecordingCompressor.Failure.mismatch` when they differ,
    /// `Failure.undecodable` when a track or the mix is not readable audio
    /// (`contentErrorCodes`), and `Failure.lowSpace`, another read or write
    /// error or `CancellationError` otherwise.
    static func prove(app: URL, mic: URL, mix: URL, micDelay: TimeInterval, in folder: URL) throws {
        do {
            try rebuildAndCompare(app: app, mic: mic, mix: mix, micDelay: micDelay, in: folder)
        } catch {
            throw classified(error)
        }
    }

    private static func rebuildAndCompare(app: URL, mic: URL, mix: URL, micDelay: TimeInterval, in folder: URL) throws {
        // Opened first, so a file that is not audio fails before any work.
        _ = try AVAudioFile(forReading: app)
        _ = try AVAudioFile(forReading: mic)
        let stored = try AVAudioFile(forReading: mix)
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try? fm.setAttributes([.posixPermissions: FileManager.ownerOnlyDirectoryPermissions], ofItemAtPath: folder.path)
        // The rebuild is a 16-bit WAV of the mix's length, whatever the
        // container the mix is kept in.
        let frames = stored.length
        let free = (try? folder.resourceValues(forKeys: [.volumeAvailableCapacityKey]))?.volumeAvailableCapacity
        if let free, Int64(free) < frames * 2 + RecordingCompactionPlan.spaceMargin { throw Failure.lowSpace }
        let rebuilt = folder.appendingPathComponent("\(UUID().uuidString).wav")
        defer { try? fm.removeItem(at: rebuilt) }
        try Task.checkCancellation()
        try AudioMixer.mix(
            appAudioPath: app, micAudioPath: mic, outputPath: rebuilt, micDelay: micDelay,
            sampleRate: AudioConstants.targetSampleRate,
        )
        try Task.checkCancellation()
        try KeptRecordingCompressor().verify(rebuilt, matches: mix)
    }
}
