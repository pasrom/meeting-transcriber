import AudioTapLib
import Core
import Foundation
import os.log

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "RecordingSidecar")

/// Metadata sidecar written next to dual-source recordings. In record-only
/// mode it is `<basename>_meta.json`, consumed by an external
/// transcription/diarization pipeline (e.g. on a Linux GPU host) so it doesn't
/// have to re-detect context the macOS client already knows. A recording the
/// app processes itself carries the same content as
/// `<basename>_recording.json`, for a later re-import.
package struct RecordingSidecar: Codable {
    /// Filename suffix appended to the recording basename to form the sidecar
    /// filename (e.g. `20260503_120000` → `20260503_120000_meta.json`).
    package static let filenameSuffix = "_meta.json"

    /// The suffix of the sidecar of a recording the pipeline processes. Not
    /// `filenameSuffix`: those recordings end up in the same `recordings/`
    /// folder as record-only output, and a consumer of that folder can take a
    /// new `_meta.json` as the sign that a recording is complete and waiting
    /// for it. A re-import reads it after `filenameSuffix`.
    package static let recordingFilenameSuffix = "_recording.json"

    /// Schema version stamped into every new sidecar. Bump when fields are
    /// added/removed/repurposed so downstream consumers can branch on it.
    /// 2 added `trigger`. 3 added `micMuteIntervals`. 4 added `titleOrigin`.
    static let currentVersion = 4

    /// How the recording was started. Consumers apply different policies to
    /// the two: a very short auto capture is usually a false trigger worth
    /// discarding, while a short manual recording is deliberate. Without this
    /// the only downstream signal is duration, which cannot tell them apart.
    package enum Trigger: String, Codable {
        /// Started by a meeting detector, including browser meetings where the
        /// user only confirmed a consent prompt the detector raised.
        case auto
        /// Started by the user picking an app in the recording picker.
        case manual
    }

    let version: Int
    package let title: String
    /// Whether `title` names the meeting. Nil on sidecars before version 4,
    /// which do not vouch for their title.
    let titleOrigin: MeetingTitleOrigin?
    package let appName: String
    package let startedAt: Date
    /// Never before `startedAt`. The file holds whole seconds, so the two are
    /// equal for a recording that started and stopped within one second.
    package let stoppedAt: Date
    package let participants: [String]
    package let micDelaySeconds: TimeInterval
    /// Seconds of the mic track the user muted. Nil on sidecars before version 3.
    let micMuteIntervals: [MicMuteInterval]? // swiftlint:disable:this discouraged_optional_collection
    package private(set) var files: Files
    /// True on the staging sidecar of a recording made in record-only mode, so
    /// a recovery neither transcribes nor sends it. Left out everywhere else:
    /// no file in the output folder has it, which is why it raised no version.
    package private(set) var recordOnly: Bool? // swiftlint:disable:this discouraged_optional_boolean

    /// Raw storage so an unrecognised value decodes as `nil` instead of
    /// throwing. `read()` swallows decode errors, so a strict `Trigger?` would
    /// let one future value discard the entire sidecar on the reimport path
    /// (title, participants and meeting-start included) rather than just the
    /// one field this build cannot interpret.
    private let triggerRaw: String?

    /// `nil` for version 1 sidecars, which predate the field, and for values
    /// introduced by a newer schema version than this build knows. Also for a
    /// recovered recording nothing says the start of.
    package var trigger: Trigger? {
        triggerRaw.flatMap(Trigger.init(rawValue:))
    }

    package struct Files: Codable, Equatable {
        let mix: String
        package let app: String?
        package let mic: String?
    }

    private enum CodingKeys: String, CodingKey {
        case version, title, titleOrigin, appName, startedAt, stoppedAt
        case participants, micDelaySeconds, micMuteIntervals, files, recordOnly
        case triggerRaw = "trigger"
    }

    package init(
        title: String,
        appName: String,
        startedAt: Date,
        stoppedAt: Date,
        participants: [String],
        micDelaySeconds: TimeInterval,
        trigger: Trigger?,
        mixFilename: String,
        appFilename: String?,
        micFilename: String?,
        micMuteIntervals: [MicMuteInterval] = [],
        titleOrigin: MeetingTitleOrigin? = nil,
    ) {
        self.version = Self.currentVersion
        self.title = title
        self.titleOrigin = titleOrigin
        self.appName = appName
        self.startedAt = startedAt
        self.stoppedAt = stoppedAt
        self.participants = participants
        self.micDelaySeconds = micDelaySeconds
        self.micMuteIntervals = micMuteIntervals
        self.triggerRaw = trigger?.rawValue
        self.files = Files(mix: mixFilename, app: appFilename, mic: micFilename)
    }

    /// The mute times for a reimport of these tracks. They apply to a mic track
    /// transcribed on its own: with the app track beside it, or in a recording
    /// that never had one. Otherwise the mix is transcribed, which holds the far end.
    package func micMuteIntervals(app: URL?, mic: URL?) -> [MicMuteInterval] {
        mic != nil && (app != nil || files.app == nil) ? micMuteIntervals ?? [] : []
    }

    /// `micDelaySeconds` when the recording has room for it, nil for a value
    /// nothing can be aligned with (see `MicDelayCheck`). The files are opened
    /// only for a delay long enough to be in doubt.
    package func usableMicDelay(app: URL?, mic: URL?) -> TimeInterval? {
        if MicDelayCheck.isPossible(micDelaySeconds, in: 0) { return micDelaySeconds }
        return MicDelayCheck.isPossible(
            micDelaySeconds,
            in: MicDelayCheck.room(
                for: micDelaySeconds,
                appSeconds: app.flatMap(AudioMixer.duration(of:)) ?? 0,
                micSeconds: mic.flatMap(AudioMixer.duration(of:)) ?? 0,
                recordedSeconds: stoppedAt.timeIntervalSince(startedAt),
            ),
        ) ? micDelaySeconds : nil
    }

    /// Writes the sidecar as `<basename>\(filenameSuffix)` into `directory`.
    /// Returns the resulting URL.
    @discardableResult
    func write(toDirectory directory: URL, basename: String) throws -> URL {
        let url = directory.appendingPathComponent("\(basename)\(Self.filenameSuffix)")
        try write(to: url)
        return url
    }

    /// Writes the sidecar to `url`, owner-only.
    package func write(to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(self)
        // Holds meeting title + participants, like the audio it sits beside.
        try FileManager.default.writeForOwnerOnly(data, to: url)
    }

    /// Decode `<directory>/<basename>\(filenameSuffix)`, or nil when missing/malformed.
    static func read(fromDirectory directory: URL, basename: String) -> Self? {
        read(from: directory.appendingPathComponent("\(basename)\(filenameSuffix)"))
    }

    /// The sidecar a re-import of `<directory>/<basename>_*.wav` goes by: the
    /// record-only one, else the one the pipeline keeps beside its recordings.
    package static func readForReimport(fromDirectory directory: URL, basename: String) -> Self? {
        read(fromDirectory: directory, basename: basename)
            ?? read(from: directory.appendingPathComponent("\(basename)\(recordingFilenameSuffix)"))
    }

    /// Write the recording sidecar of `recording` beside its mix, for a
    /// recording the pipeline is about to process. Stage 3 moves it out of
    /// staging with the mix. Without it a later re-import of the tracks would
    /// take the mic offset as zero and lose the mute times, and a recording
    /// whose job was lost its title. A failed write is logged and costs only
    /// what the file would say.
    package static func writeRecordingSidecar(
        for recording: RecordingResult,
        title: MeetingTitle,
        appName: String,
        trigger: Trigger,
        participants: [String],
        recordOnly: Bool = false,
    ) {
        guard let url = recordingSidecarURL(besideMix: recording.mixPath) else { return }
        var sidecar = Self(
            title: title.text,
            appName: appName,
            startedAt: recording.recordingStartDate,
            stoppedAt: recording.recordingStopDate,
            participants: participants,
            micDelaySeconds: recording.micDelay,
            trigger: trigger,
            mixFilename: recording.mixPath.lastPathComponent,
            appFilename: recording.appPath?.lastPathComponent,
            micFilename: recording.micPath?.lastPathComponent,
            micMuteIntervals: recording.micMuteIntervals,
            titleOrigin: title.origin,
        )
        if recordOnly { sidecar.recordOnly = true }
        do {
            try sidecar.write(to: url)
        } catch {
            // Redacted: the error names the file, whose name can carry the title.
            logger.warning("Recording sidecar not written: \(error.localizedDescription, privacy: .private)")
        }
    }

    /// The recording sidecar of the recording whose mix is `mix`, a file named
    /// `<stem>_mix.<ext>` for one of `extensions`: `<stem>_recording.json`
    /// beside it. Nil for any other name. WAV only by default, which is what
    /// the staging paths need; a mix kept in the output folder passes
    /// `RecordingFileSuffix.keptExtensions`.
    package static func recordingSidecarURL(
        besideMix mix: URL, extensions: [String] = [RecordingFileSuffix.wavExtension],
    ) -> URL? {
        guard let track = RecordingFileSuffix.keptTrack(of: mix.lastPathComponent, extensions: extensions),
              track.suffix == RecordingFileSuffix.mix else { return nil }
        return mix.deletingLastPathComponent().appendingPathComponent(track.stem + recordingFilenameSuffix)
    }

    /// The recording sidecar beside `mix`, for orphan recovery. Nil without
    /// one this build can read, and for one whose `files.mix` names another
    /// file: that sidecar was not written for this recording, and its offset
    /// would shift the merge as wrongly as zero.
    package static func recorded(besideMix mix: URL) -> Self? {
        guard let url = recordingSidecarURL(besideMix: mix), let sidecar = read(from: url),
              sidecar.files.mix == mix.lastPathComponent else { return nil }
        return sidecar
    }

    /// `title` and whether it names the meeting, for a recording recovered
    /// under it. Nil for a blank one.
    package var recordedTitle: MeetingTitle? {
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return MeetingTitle(text: title, origin: titleOrigin ?? .placeholder)
    }

    /// Rewrite the recording sidecar at `source` as
    /// `<directory>/<stem>_recording.json`, its file names following the
    /// tracks onto `stem`, and remove `source` when that is another file.
    /// Each name keeps its own container: a rename of a recording whose
    /// tracks were compressed names the `.flac` files it carried.
    /// Returns the file written. Nil when `source` holds no sidecar this build
    /// can read or the write failed; `source` stays then.
    @discardableResult
    package static func moveRecordingSidecar(from source: URL, toDirectory directory: URL, stem: String) -> URL? {
        guard var sidecar = read(from: source) else { return nil }
        func renamed(_ old: String, _ suffix: String) -> String {
            let fileExtension = RecordingFileSuffix.keptTrack(of: old)?.fileExtension ?? RecordingFileSuffix.wavExtension
            return stem + RecordingFileSuffix.kept(suffix, extension: fileExtension)
        }
        sidecar.files = Files(
            mix: renamed(sidecar.files.mix, RecordingFileSuffix.mix),
            app: sidecar.files.app.map { renamed($0, RecordingFileSuffix.app) },
            mic: sidecar.files.mic.map { renamed($0, RecordingFileSuffix.mic) },
        )
        let target = directory.appendingPathComponent(stem + recordingFilenameSuffix)
        let fm = FileManager.default
        let replacing = fm.fileExists(atPath: target.path)
        do {
            try sidecar.write(to: target)
        } catch {
            // Written but not made owner-only: still the file to keep. Only
            // when nothing was there before, which could be the old content.
            guard !replacing, fm.fileExists(atPath: target.path) else { return nil }
        }
        if target.standardizedFileURL != source.standardizedFileURL {
            try? fm.removeItem(at: source)
        }
        return target
    }

    /// This sidecar with each file name in `files` passed through `rename`,
    /// for a rewrite after the tracks changed container. Only the names
    /// change; `files.mix` is always written, whether or not that file is
    /// still there.
    package func withTrackNames(_ rename: (String) -> String) -> Self {
        var copy = self
        copy.files = Files(mix: rename(files.mix), app: files.app.map(rename), mic: files.mic.map(rename))
        return copy
    }

    /// Decode the sidecar at `url`, or nil when missing/malformed.
    package static func read(from url: URL) -> Self? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(Self.self, from: data)
    }
}
