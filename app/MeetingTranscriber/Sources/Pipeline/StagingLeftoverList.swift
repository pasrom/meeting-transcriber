import Core
import Foundation
import os.log

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "StagingLeftoverList")

/// A recording whose job is finished with it or gone, and whose files still
/// sit in staging: where they are, and the name they have to get.
struct StagingLeftover: Codable, Equatable {
    /// The stem of the job's transcript and notes, which the job took with it.
    let stem: String
    let mix: URL?
    let app: URL?
    let mic: URL?
    /// What the job was meant to produce, once that is written. Without it the
    /// recording is the only copy of the meeting and is never deleted.
    var output: URL?

    /// The stem comes from a file and becomes the name of a file that is
    /// replaced if it exists: it must not lead out of its folder.
    var namesAFile: Bool {
        !stem.isEmpty && !stem.contains("/") && !stem.contains("..")
    }

    var files: [URL] {
        [mix, app, mic].compactMap(\.self)
    }
}

private extension StagingLeftover {
    func names(_ paths: [URL]) -> Bool {
        let keys = Set(paths.map(\.standardizedFileURL.path))
        return files.contains { keys.contains($0.standardizedFileURL.path) }
    }
}

/// File-backed list of the recordings a later move has to pick up, written when
/// a job leaves its recording behind and cleared once that has moved.
///
/// A list rather than a rule about what staging holds: recordings from before
/// this list existed look the same there and are marked processed as well, but
/// can be years of them, dismissed ones included. Nothing seeds it from the
/// folder, so those stay where they are.
///
/// One JSON file (`staging_leftovers.json` in `logDir`), atomic and owner-only
/// like `ProcessedRecordingsLedger`: it holds paths and meeting titles. One
/// that cannot be read counts as empty, which leaves its recordings in staging,
/// and is set aside before the next write.
struct StagingLeftoverList {
    static let filename = "staging_leftovers.json"

    let logDir: URL

    private var path: URL {
        logDir.appendingPathComponent(Self.filename)
    }

    func load() -> [StagingLeftover] {
        (try? read()) ?? []
    }

    /// The files a later move takes to the output folder, standardized.
    func pathsToMove() -> Set<String> {
        Set(load().filter(\.namesAFile).flatMap(\.files).map(\.standardizedFileURL.path))
    }

    /// Nothing when there is no file.
    private func read() throws -> [StagingLeftover] {
        let data: Data
        do {
            data = try Data(contentsOf: path)
        } catch CocoaError.fileReadNoSuchFile {
            return []
        }
        return try JSONDecoder().decode([StagingLeftover].self, from: data)
    }

    /// Put `leftover` on the list in place of every entry that names one of
    /// `files`, or with nil just take those off.
    func replaceEntries(naming files: [URL], with leftover: StagingLeftover? = nil) {
        let list = load()
        let others = list.filter { !$0.names(files) }
        let updated = leftover.map { others + [$0] } ?? others
        if updated != list { save(updated) }
    }

    /// The output of the job whose files have `stem`, if its recording is listed.
    func output(ofStem stem: String) -> URL? {
        load().first { $0.stem == stem }?.output
    }

    /// Record that `output` was written for the job with `files`.
    func noteOutput(_ output: URL, of files: [URL]) {
        let list = load()
        var updated = list
        for index in updated.indices where updated[index].names(files) {
            updated[index].output = output
        }
        if updated != list { save(updated) }
    }

    /// A file that is there and is no list: damaged, or a newer version's. The
    /// save stops when it cannot be set aside.
    private func setAsideIfUnreadable() throws {
        do {
            _ = try read()
        } catch {
            logger.error("Staging leftovers not readable, set aside: \(error.logText, privacy: .public)")
            let stamp = DateFormatter.filenameStamp("yyyyMMdd-HHmmss").string(from: Date())
            let aside = logDir.appendingPathComponent("\(Self.filename).corrupt-\(stamp)-\(UUID().uuidString.prefix(8))")
            try FileManager.default.moveItem(at: path, to: aside)
        }
    }

    private func save(_ list: [StagingLeftover]) {
        do {
            try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
            try setAsideIfUnreadable()
            try FileManager.default.writeForOwnerOnly(JSONEncoder().encode(list), to: path)
        } catch {
            logger.error("Failed to write staging leftovers: \(error.logText, privacy: .public)")
        }
    }
}
