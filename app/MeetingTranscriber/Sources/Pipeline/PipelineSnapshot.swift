import Foundation

/// Pure I/O helpers for persisting `PipelineQueue`'s `[PipelineJob]` array
/// to disk and reading it back. Extracted from `PipelineQueue` so the
/// serialization + atomic-rename mechanics can be exercised without
/// constructing a full queue + speaker DB + engine wiring, and so the
/// save side can later run off the main actor without touching the rest
/// of `PipelineQueue`'s `@MainActor` surface.
///
/// File names mirror what `PipelineQueue` used inline before the
/// extraction (`pipeline_queue.json` final, `pipeline_queue.tmp` staging)
/// so existing on-disk snapshots load unchanged after upgrade.
package enum PipelineSnapshot {
    static let snapshotFilename = "pipeline_queue.json"
    static let stagingFilename = "pipeline_queue.tmp"

    /// JSON-encode `jobs` and atomically replace any existing snapshot at
    /// `logDir/pipeline_queue.json`. The staging write goes to
    /// `pipeline_queue.tmp` first; `replaceItemAt` (which lowers to
    /// `renamex_np` on macOS) swaps it in.
    ///
    /// What this version cannot read in that snapshot is copied aside first and
    /// carried over: see `PipelineSnapshot+Unreadable.swift`.
    ///
    /// - Throws: `EncodingError` from JSONEncoder, or any
    ///   `FileManager` / `Data.write` I/O error, also when the snapshot in
    ///   place cannot be opened. It then stays as it is.
    static func save(_ jobs: [PipelineJob], to logDir: URL) throws {
        let data = try encode(jobs, carrying: jobsToCarryOver(in: logDir))
        let stagingPath = logDir.appendingPathComponent(stagingFilename)
        try data.write(to: stagingPath)
        let snapshotPath = logDir.appendingPathComponent(snapshotFilename)
        _ = try FileManager.default.replaceItemAt(snapshotPath, withItemAt: stagingPath)
        // After the swap, which keeps the permissions of the file it replaces.
        try? FileManager.default.restrictToOwner(snapshotPath)
    }

    // swiftlint:disable discouraged_optional_collection
    /// Read + JSON-decode the snapshot at `logDir/pipeline_queue.json`.
    ///
    /// - Returns: the jobs that decode, or `nil` if no snapshot file exists.
    ///   One that does not costs only itself.
    ///   `nil` vs an empty array is load-bearing: the caller logs a
    ///   different message ("No pipeline snapshot to restore" vs
    ///   "Snapshot loaded but no recoverable jobs") so flattening into
    ///   `[]` on missing-file would lose that distinction.
    /// - Throws: any read failure, or a `DecodingError` for a file that is no
    ///   job list. Caller decides how to recover (PipelineQueue logs + drops
    ///   the load; the next `save` copies the file aside).
    package static func load(from logDir: URL) throws -> [PipelineJob]? {
        try read(from: logDir).map { try contents(of: $0).jobs }
    }
    // swiftlint:enable discouraged_optional_collection
}
