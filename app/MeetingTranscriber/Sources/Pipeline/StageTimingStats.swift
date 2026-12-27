import Core
import Foundation
import os.log

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "StageTimingStats")

/// A pipeline stage whose wall-clock duration we track. The raw values are the
/// `stage_timing.jsonl` wire contract; map from a `JobState` via the
/// `init?(jobState:)` below.
package enum StageKind: String, Codable, CaseIterable {
    /// The echo canceller's run on the microphone track. Not a `JobState`: it
    /// happens inside `.transcribing`, before either track is transcribed, and
    /// is timed by the caller rather than by a state change. Its own kind
    /// because it costs several times what transcription does and runs on
    /// only the few recordings that carry echo, so folded into transcribing it
    /// skewed that average for every job and left its own cost unmeasured.
    /// Listed first because it runs first.
    case echoCancelling // swiftlint:disable:this raw_value_for_camel_cased_codable_enum
    case transcribing
    case diarizing
    // swiftlint:disable:next raw_value_for_camel_cased_codable_enum
    case generatingProtocol

    package var label: String {
        switch self {
        case .echoCancelling: "Echo cancellation"
        case .transcribing: "Transcribing"
        case .diarizing: "Diarizing"
        case .generatingProtocol: "Generating notes"
        }
    }

    /// Whether the engine and diarizer mode are comparability tags for this
    /// stage. The canceller's cost depends on neither, so its events carry
    /// neither and its average is not split by them.
    package var isEngineScoped: Bool {
        self != .echoCancelling
    }

    /// The timed stage a `JobState` corresponds to, or nil for non-timed states
    /// (`.waiting`, `.speakerNamingPending`, `.done`, `.error`). The speaker-
    /// naming wait is its own state, so its human-paced duration is never
    /// attributed to diarization. Never `.echoCancelling`, which is a part of
    /// `.transcribing` rather than a state of its own.
    package init?(jobState: JobState) {
        switch jobState {
        case .transcribing: self = .transcribing
        case .diarizing: self = .diarizing
        case .generatingProtocol: self = .generatingProtocol
        default: return nil
        }
    }
}

/// One row in the JSONL stage-timing log: how long a single pipeline stage of a
/// single job took, plus the audio length it processed so a real-time factor is
/// derivable. `engine` / `diarizerMode` are context tags that make averages
/// comparable (a Sortformer diarization is not the same cost as an offline one).
package struct StageTimingEvent: Codable, Equatable {
    let ts: Date
    let jobID: UUID
    let stage: StageKind
    let wallClockSeconds: Double
    /// Seconds of audio the stage processed (last segment end). 0 when unknown.
    let audioSeconds: Double
    let engine: String?
    let diarizerMode: String?
}

/// Identifies one configuration whose timings are comparable. Averages only
/// mean something within a config: a Parakeet transcription is much faster than a
/// WhisperKit one, and a Sortformer diarization is far slower than an offline one, so the
/// norm must be per (stage, engine, diarizer-mode).
package struct StageConfig: Hashable {
    package let stage: StageKind
    package let engine: String?
    package let diarizerMode: String?
}

package enum StageTimingStats {
    /// Aggregate of one stage over a set of events. Returned keyed by stage, so
    /// the stage itself is the dictionary key, not a field here.
    package struct StageAggregate: Equatable {
        package let count: Int
        /// Mean wall-clock duration — the intuitive "how long does it usually
        /// take" number shown in the menu and Settings.
        package let avgWallClockSeconds: Double
        /// Average real-time factor = processing-seconds per second of audio,
        /// computed as a ratio of totals (sum of wall-clock over sum of audio)
        /// so a long meeting weighs more than a short one — the right basis for
        /// "how long will THIS meeting take". `nil` when no event carried a
        /// positive audio duration (can't normalise).
        package let avgRTF: Double?
    }

    /// Compute the count / average wall-clock / average RTF for one group of
    /// events. Events whose `audioSeconds <= 0` still count toward `count` and
    /// `avgWallClockSeconds` but are excluded from the RTF ratio so they neither
    /// divide by zero nor skew throughput.
    private static func aggregateGroup(_ events: [StageTimingEvent]) -> StageAggregate {
        let count = events.count
        let avgWall = events.reduce(0.0) { $0 + $1.wallClockSeconds } / Double(count)
        let withAudio = events.filter { $0.audioSeconds > 0 }
        let avgRTF: Double?
        if withAudio.isEmpty {
            avgRTF = nil
        } else {
            let totalWall = withAudio.reduce(0.0) { $0 + $1.wallClockSeconds }
            let totalAudio = withAudio.reduce(0.0) { $0 + $1.audioSeconds }
            avgRTF = totalWall / totalAudio
        }
        return StageAggregate(count: count, avgWallClockSeconds: avgWall, avgRTF: avgRTF)
    }

    /// Group events by stage (blending all engines/modes).
    static func aggregate(events: [StageTimingEvent]) -> [StageKind: StageAggregate] {
        Dictionary(grouping: events, by: \.stage).mapValues(aggregateGroup)
    }

    /// Group events by full (stage, engine, diarizer-mode) configuration, so the
    /// Settings view can show comparable per-config numbers.
    package static func aggregateByConfig(events: [StageTimingEvent]) -> [StageConfig: StageAggregate] {
        Dictionary(grouping: events) { event in
            StageConfig(stage: event.stage, engine: event.engine, diarizerMode: event.diarizerMode)
        }.mapValues(aggregateGroup)
    }

    /// Whether a still-running stage is taking meaningfully longer than its norm
    /// — for an informational "longer than usual" hint, never an action.
    /// Requires BOTH a ratio overrun AND an absolute floor, so a tiny stage
    /// (whose average is a few seconds) doesn't trip on ordinary jitter — the
    /// same small-denominator guard the build-perf tracker uses.
    package static func isSlowerThanUsual(
        elapsed: Double, average: Double,
        marginFactor: Double = 1.5, minOverrunSeconds: Double = 30,
    ) -> Bool {
        average > 0 && elapsed > average * marginFactor && (elapsed - average) >= minOverrunSeconds
    }
}

/// JSONL writer for stage-timing events. One file per app install,
/// owner-readable (chmod 0600 on first creation). Production callers use the
/// no-arg `init()`; tests pass an explicit `path:` to avoid polluting the real
/// log. Rows are appended; those past `retentionDays` leave with the first
/// append of an instance, so about once per launch.
package actor StageTimingLog {
    package static let defaultPath = AppPaths.dataDir.appendingPathComponent("stage_timing.jsonl")

    /// The longest span the statistics in Settings show. The file is read whole
    /// after every stage, so it does not keep what nothing reads.
    package static let retentionDays = 90

    private let path: URL
    private var hasDroppedExpired = false
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    package init(path: URL = StageTimingLog.defaultPath) {
        self.path = path
        self.encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        self.decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
    }

    func append(_ events: [StageTimingEvent]) {
        guard !events.isEmpty else { return }
        do {
            try FileManager.default.createDirectory(
                at: path.deletingLastPathComponent(), withIntermediateDirectories: true,
            )

            if !FileManager.default.fileExists(atPath: path.path) {
                FileManager.default.createFile(
                    atPath: path.path, contents: nil,
                    attributes: [.posixPermissions: 0o600],
                )
            }

            if !hasDroppedExpired {
                hasDroppedExpired = true
                do {
                    try dropExpired()
                } catch {
                    logger.error("Failed to drop expired stage-timing events: \(error.logText, privacy: .public)")
                }
            }

            let handle = try FileHandle(forWritingTo: path)
            defer { try? handle.close() }
            try handle.seekToEnd()
            for event in events {
                let line = try encoder.encode(event) + Data([0x0A])
                try handle.write(contentsOf: line)
            }
            try handle.synchronize()
        } catch {
            logger.error("Failed to append stage-timing events: \(error.logText, privacy: .public)")
        }
    }

    /// All a row needs to be dated, so a row written by a newer version stays too.
    private struct DatedRow: Decodable {
        let ts: Date
    }

    /// Rewrites the file without its expired rows and those without a readable
    /// date, such as one cut short. Touches nothing when there are none.
    private func dropExpired() throws {
        let cutoff = Date().addingTimeInterval(-Double(Self.retentionDays) * 86400)
        let rows = try Data(contentsOf: path).split(separator: 0x0A)
        let current = rows.filter { row in
            guard let dated = try? decoder.decode(DatedRow.self, from: Data(row)) else { return false }
            return dated.ts >= cutoff
        }
        guard current.count < rows.count else { return }
        try Data(current.flatMap { $0 + [0x0A] }).write(to: path, options: .atomic)
        try FileManager.default.restrictToOwner(path)
    }

    /// Load events with `ts` within the last `interval` seconds. Skips lines that
    /// fail to decode (forward-compat for future schema changes).
    package func loadRecent(within interval: TimeInterval, now: Date = Date()) -> [StageTimingEvent] {
        guard let data = try? Data(contentsOf: path),
              let text = String(data: data, encoding: .utf8) else { return [] }
        let cutoff = now.addingTimeInterval(-interval)
        var out: [StageTimingEvent] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let lineData = line.data(using: .utf8),
                  let event = try? decoder.decode(StageTimingEvent.self, from: lineData),
                  event.ts >= cutoff else { continue }
            out.append(event)
        }
        return out
    }
}
