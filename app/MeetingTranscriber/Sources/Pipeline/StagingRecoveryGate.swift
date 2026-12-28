import Audio
import Core

// One staging recovery at a time in this process, each judging file ages from
// when it was asked for.
//
// Every queue rebuild starts a staging recovery (ledger seeding, header repair,
// crash re-mix, temp cleanup). Two that overlap on one crashed stem can end with a
// microphone-only mix over the complete one: the second finds the stem not yet
// mixed, the first mixes it and consumes the raw app temp, and the second
// rebuilds from the microphone track alone. The cleanup of one can also delete
// a raw temp the other is about to re-mix.
//
// The gate is a serial queue. A caller waits by suspending, not by parking a
// thread of the cooperative pool: the work runs on the gate's own queue. It
// covers this process only. That there is no second one on the same folder is
// up to `InstanceLock`, which lets the dev and the release build run together.
//
// A recovery that waited behind another (a re-mix of a long recording takes
// minutes) still tells a crashed recording from a live one by the time of its
// request: every age guard in the work is measured from `requestedAt`, so a
// recording that began while it waited, and whose tracks then stopped
// advancing, does not become eligible merely because the wait was long.
import Foundation
import os.log

package enum StagingRecoveryGate {
    private static let queue = DispatchQueue(label: "com.meetingtranscriber.staging-recovery", qos: .utility)

    /// The staging recovery production runs on each queue build: create the
    /// processed-recordings ledger if there is none yet, repair unfinalized
    /// headers, re-mix crashed recordings, delete the temps nobody needs, in
    /// that order and through the gate. What an owner-only write cut off by the
    /// end of the process left in `staging`, the ledger's folder or one of
    /// `otherOwnFolders` goes last. Those must be the app's own.
    /// `minAge` is the age guard of all but the ledger, measured back from
    /// `requestedAt`. Returns the stems of the
    /// recordings that hold audio and could not be mixed; it stays in place.
    /// Each is tried once per process, or again when the disk has more room
    /// (`FailedRecoveries`), and returned the first time only.
    ///
    /// The ledger comes first because its one-time migration seeds every mix
    /// in staging as processed: after the re-mix it would seed the recovered
    /// mix too, and the orphan scan would never queue it. Inside the gate, so
    /// an overlapping recovery cannot re-mix between this one's check for a
    /// ledger and its listing of the folder.
    @discardableResult
    package static func recover(
        in staging: URL,
        seeding ledger: ProcessedRecordingsLedger,
        otherOwnFolders: [URL] = [],
        requestedAt: Date = Date(),
        minAge: TimeInterval = 30,
        failures: FailedRecoveries = .ofThisProcess,
    ) async -> [String] {
        await run {
            var failed: [String] = []
            ledger.migrate(recordingsDir: staging)
            let repaired = WavHeaderRepair.repairUnfinalized(in: staging, minAge: minAge, now: requestedAt)
            if repaired > 0 { logger.info("Repaired \(repaired) unfinalized recording(s) on launch") }
            let recovered = DualSourceRecorder.recoverCrashedRecordings(
                in: staging, minAge: minAge, now: requestedAt,
                skipping: { failures.contains($0, in: staging) },
                onFailure: { stem in
                    if failures.insert(stem, in: staging) { failed.append(stem) }
                },
            )
            if recovered > 0 { logger.info("Recovered \(recovered) crashed recording(s) on launch") }
            DualSourceRecorder.cleanupTempFiles(recordingsDir: staging, minAge: minAge, now: requestedAt)
            // Older than this process too, so none of its own writes goes.
            let cutoff = min(DualSourceRecorder.launchedAt, requestedAt.addingTimeInterval(-minAge))
            for folder in [staging, ledger.logDir] + otherOwnFolders {
                FileManager.default.removeUnfinishedOwnerOnlyWrites(in: folder, olderThan: cutoff)
            }
            return failed
        }
    }

    /// Run `work` once every staging recovery started before it in this
    /// process has finished.
    @discardableResult
    static func run<Result: Sendable>(_ work: @escaping @Sendable () -> Result) async -> Result {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: work()) }
        }
    }
}

/// The recordings a staging recovery of this process could not mix. Each try
/// reads the whole raw app temp and writes the app track, and every start of
/// watching runs a recovery, so without this one that can never be mixed would
/// cost that each time. The next launch starts with none and tries again, and
/// so does a recovery that finds clearly more free space than the try left: a
/// full disk is the usual reason.
package final class FailedRecoveries: Sendable {
    package static let ofThisProcess = FailedRecoveries()

    /// More than other programs free by the way, and room for the tracks and
    /// the mix of a recording of some hours.
    static let clearlyMoreBytes: Int64 = 1_000_000_000

    /// The free space each failed try left, by the path of the recording.
    private let freeAfterTry = OSAllocatedUnfairLock(initialState: [String: Int64]())
    private let freeBytes: @Sendable (URL) -> Int64

    package init(freeBytes: @escaping @Sendable (URL) -> Int64 = FailedRecoveries.freeBytes(at:)) {
        self.freeBytes = freeBytes
    }

    func contains(_ stem: String, in staging: URL) -> Bool {
        let path = Self.path(stem, in: staging)
        guard let before = freeAfterTry.withLock({ $0[path] }) else { return false }
        return freeBytes(staging) < before + Self.clearlyMoreBytes
    }

    /// Whether this is the first failure of the recording in this process.
    func insert(_ stem: String, in staging: URL) -> Bool {
        let path = Self.path(stem, in: staging)
        let free = freeBytes(staging)
        return freeAfterTry.withLock { $0.updateValue(free, forKey: path) } == nil
    }

    package static func freeBytes(at folder: URL) -> Int64 {
        let attributes = try? FileManager.default.attributesOfFileSystem(forPath: folder.path)
        return attributes?[.systemFreeSize] as? Int64 ?? 0
    }

    private static func path(_ stem: String, in staging: URL) -> String {
        staging.standardizedFileURL.appendingPathComponent(stem).path
    }
}

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "StagingRecovery")
