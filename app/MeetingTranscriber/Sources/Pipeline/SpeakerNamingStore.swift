import Core
import Foundation
import os.log
import ProtocolGen
import SpeechProcessing

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "SpeakerNamingStore")

/// Disk persistence for a job's speaker-naming sidecars, keyed by a per-job
/// `slug`. Pure I/O over a single `outputDir` (the protocol output folder) —
/// it holds no queue/job state, so naming-persistence behaviour can be
/// unit-tested without constructing a `PipelineQueue`. Extracted from
/// `PipelineQueue` as the first step of unbundling its speaker-naming concern.
///
/// Sidecar layout under `<outputDir>/recordings/`:
/// - `<slug>_naming.json`  — the `SpeakerNamingData` payload, which has the transcript's text (owner-only)
/// - `<slug>_16k.wav`, `<slug>_app_16k.wav`, `<slug>_mic_16k.wav` — audio for re-diarization
/// - `<slug>_segments.json` — cached transcript segments for late re-assignment (owner-only)
struct SpeakerNamingStore {
    /// Protocol output directory; the `recordings/` subfolder holds the
    /// sidecars. `nil` disables all I/O (skeleton queues / tests without an
    /// output dir) — every method is then a no-op.
    ///
    /// Opens no security scope of its own. A store on the queue's own output
    /// root is covered by the scope `PipelineQueue` holds for its lifetime. A
    /// store built on a job's recorded `sidecarOutputDir` (restore and its
    /// cleanup) is covered only while that folder is still the current root; an
    /// earlier output folder is unreachable in the sandboxed build, and opening
    /// a scope here would not help, since a URL decoded from the snapshot
    /// carries none.
    let outputDir: URL?

    /// Filesystem slug for a job's persisted artefacts. Embeds the job's
    /// short-id so two back-to-back same-title meetings (e.g. a recurring
    /// "Daily Standup") can't clobber each other on disk and confuse snapshot
    /// rebuild — without it both jobs would resolve to the same
    /// `<title>_naming.json` and the second save would overwrite the first,
    /// then both UUIDs would map to the survivor.
    static func slug(title: String, jobID: UUID, startTime: Date) -> String {
        ProtocolGenerator.basename(
            title: title,
            startTime: startTime,
            shortID: PipelineJob.shortID(for: jobID),
        )
    }

    /// The per-slug sidecars this store owns, as one list so the cleanup and
    /// the tests that pin it cannot drift apart. `namingJSONSuffix` is kept
    /// separate because `deleteNamingJSON` removes only that one.
    static let namingJSONSuffix = "_naming.json"
    static let segmentsSuffix = "_segments.json"
    static let mixSuffix = "_16k.wav"
    static let appTrackSuffix = "_app_16k.wav"
    static let micTrackSuffix = "_mic_16k.wav"
    static let sidecarSuffixes = [mixSuffix, appTrackSuffix, micTrackSuffix, segmentsSuffix]

    var recordingsDir: URL? {
        outputDir?.appendingPathComponent("recordings")
    }

    // FluidAudio embeddings can contain NaN/Inf for short or silent segments.
    // The default JSON coders reject non-conforming floats — encode/decode them
    // as these string tokens instead. The encode and decode token sets MUST
    // match for embeddings to round-trip, so build both from one place.
    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.nonConformingFloatEncodingStrategy = .convertToString(
            positiveInfinity: "Infinity", negativeInfinity: "-Infinity", nan: "NaN",
        )
        return encoder
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.nonConformingFloatDecodingStrategy = .convertFromString(
            positiveInfinity: "Infinity", negativeInfinity: "-Infinity", nan: "NaN",
        )
        return decoder
    }

    /// Persist naming data as `<slug>_naming.json`. Throws on encode/write
    /// failure so the caller can surface a job warning — the store itself stays
    /// I/O-only and queue-state-free. No-op when `outputDir` is `nil`.
    func save(_ data: PipelineQueue.SpeakerNamingData, slug: String) throws {
        guard let recordingsDir else { return }
        try? FileManager.default.createDirectory(at: recordingsDir, withIntermediateDirectories: true)
        let path = recordingsDir.appendingPathComponent("\(slug)\(Self.namingJSONSuffix)")
        let json = try Self.makeEncoder().encode(data)
        // Carries per-speaker voice embeddings and the words of the meeting.
        try FileManager.default.writeForOwnerOnly(json, to: path)
    }

    /// The naming data stored for `slug`, nil when there is none: the output
    /// folder is there, and the file is not or holds nothing this version can
    /// decode, which waiting does not change. Throws when the folder is not
    /// there or the file cannot be read, since a drive that is not connected
    /// and data that is gone need opposite answers from the restore.
    func load(slug: String) throws -> PipelineQueue.SpeakerNamingData? {
        guard let outputDir, let recordingsDir else { return nil }
        let path = recordingsDir.appendingPathComponent("\(slug)\(Self.namingJSONSuffix)")
        guard FileManager.default.fileExists(atPath: path.path) else {
            guard FileManager.default.fileExists(atPath: outputDir.path) else { throw CocoaError(.fileReadNoSuchFile) }
            return nil
        }
        let json = try Data(contentsOf: path)
        do {
            return try Self.makeDecoder().decode(PipelineQueue.SpeakerNamingData.self, from: json)
        } catch {
            // The kind only: a decoding error can quote names from the file.
            logger.error("naming_data_undecodable bytes=\(json.count, privacy: .public)")
            return nil
        }
    }

    /// The cached transcript segments, or nil when the file is absent or
    /// undecodable.
    func loadTranscriptSegments(slug: String) -> [TimestampedSegment]? { // swiftlint:disable:this discouraged_optional_collection
        guard let recordingsDir else { return nil }
        let path = recordingsDir.appendingPathComponent("\(slug)\(Self.segmentsSuffix)")
        // Earlier versions wrote this file readable by others.
        try? FileManager.default.restrictToOwner(path)
        guard let json = try? Data(contentsOf: path) else { return nil }
        return try? JSONDecoder().decode([TimestampedSegment].self, from: json)
    }

    /// Whether a slug still has naming data on disk.
    ///
    /// Read by the snapshot restore: a confirm drops this the moment it has
    /// rewritten the transcript, so finding it means the rewrite did not
    /// happen and the transcript still carries the auto-names.
    ///
    /// Existence, deliberately, not a successful decode. False is the dangerous
    /// direction here: it yields `.resumeProtocolOnly`, which publishes the
    /// auto-names and discards what the user confirmed, while true only costs a
    /// re-run that asks again. A file that does not decode is most likely one
    /// this build's type has moved past, and answering "absent" for it would
    /// drop confirmed names for every sidecar written before the change.
    func hasNamingData(slug: String?) -> Bool {
        guard let slug else { return false }
        return hasSidecar(slug: slug, suffix: Self.namingJSONSuffix)
    }

    /// Whether this store's folder holds the given sidecar of `slug`.
    ///
    /// The probe a reader needs: a recorded folder is not proof that the write
    /// landed, so "which folder holds this job's audio" is a question about the
    /// filesystem, not about the order the folders were recorded in.
    func hasSidecar(slug: String, suffix: String) -> Bool {
        guard let recordingsDir else { return false }
        return FileManager.default.fileExists(
            atPath: recordingsDir.appendingPathComponent("\(slug)\(suffix)").path,
        )
    }

    /// Delete only the `<slug>_naming.json` sidecar. Audio/segment sidecars are
    /// the concern of `cleanupSidecarFiles`.
    func deleteNamingJSON(slug: String?) {
        guard let slug, let recordingsDir else { return }
        Self.remove(recordingsDir.appendingPathComponent("\(slug)\(Self.namingJSONSuffix)"))
    }

    /// Delete only the cached transcript segments. Like the naming data, they
    /// contain what was said, and must not outlive a job when separate
    /// raw-transcript output is disabled.
    func deleteTranscriptSegments(slug: String?) throws {
        guard let slug, let recordingsDir else { return }
        let path = recordingsDir.appendingPathComponent("\(slug)\(Self.segmentsSuffix)")
        guard FileManager.default.fileExists(atPath: path.path) else { return }
        try FileManager.default.removeItem(at: path)
    }

    /// Delete the 16 kHz audio and segment sidecar files for a slug.
    func cleanupSidecarFiles(slug: String?) {
        guard let slug, let recordingsDir else { return }
        for suffix in Self.sidecarSuffixes {
            Self.remove(recordingsDir.appendingPathComponent("\(slug)\(suffix)"))
        }
    }

    /// Best-effort removal. A file that is not there is the normal case (not
    /// every job has every sidecar); any other failure, a missing security
    /// scope among them, is logged rather than dropped. The path is private
    /// because the file name carries the meeting title.
    private static func remove(_ url: URL) {
        do {
            try FileManager.default.removeItem(at: url)
        } catch CocoaError.fileNoSuchFile {
            return
        } catch {
            logger.warning(
                "Could not remove naming sidecar \(url.lastPathComponent, privacy: .private): \((error as NSError).domain, privacy: .public) \((error as NSError).code, privacy: .public)",
            )
        }
    }
}
