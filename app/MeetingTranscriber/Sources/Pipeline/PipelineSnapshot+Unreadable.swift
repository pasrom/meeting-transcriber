import Core
import Foundation
import os.log

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "PipelineSnapshot")

/// What happens to the parts of `pipeline_queue.json` this version cannot read:
/// a job a newer version saved before a downgrade, a damaged entry, or a file
/// that is no job list at all.
///
/// The other jobs are loaded. A job that cannot be read is written back as it
/// was with every save, so the version that knows it finds it again, and before
/// the first save the file as found is copied aside. All of it hangs on the
/// file, not on a queue having loaded it, so no save can come first.
extension PipelineSnapshot {
    /// What a snapshot file holds, entry by entry.
    struct Contents {
        var jobs: [PipelineJob] = []
        /// How many entries are not a job this version can read.
        var unreadableCount = 0
        /// Those among them that are JSON objects, as found. Anything else
        /// (`null`, a number) names no meeting and is only in the copy.
        var unreadableJobs: [[String: Any]] = []
    }

    /// The copy just made of a file that could not be read in full.
    package struct SetAside: Equatable {
        package let copy: URL
        /// Nil when the file is no job list, so nobody can tell how many.
        package let unreadableCount: Int?
    }

    /// The file's bytes, nil when there is none or it holds only whitespace.
    static func read(from logDir: URL) throws -> Data? {
        let data: Data
        do {
            data = try Data(contentsOf: logDir.appendingPathComponent(snapshotFilename))
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
        return data.contains { !" \t\r\n".utf8.contains($0) } ? data : nil
    }

    /// Throws only when `data` is no JSON array: then nothing can be told apart.
    static func contents(of data: Data) throws -> Contents {
        let entries = try JSONDecoder().decode([Entry].self, from: data)
        var contents = Contents(jobs: entries.compactMap(\.job))
        contents.unreadableCount = entries.count - contents.jobs.count
        guard contents.unreadableCount > 0 else { return contents }
        // Refuses a number no type can hold, which the decoder above only
        // trips over in the job that has it. That job is then only in the copy.
        let raw = try? JSONSerialization.jsonObject(with: data) as? [Any]
        contents.unreadableJobs = zip(entries, raw ?? [])
            .compactMap { entry, raw in entry.job == nil ? raw as? [String: Any] : nil }
        return contents
    }

    /// Copy the file aside if it cannot be read in full and what cannot be read
    /// is in no earlier copy. Returns the copy nobody has been told about yet,
    /// made here or by a save before, and only once. Throws when the file
    /// cannot be opened or not be copied.
    package static func setAsideIfUnreadable(in logDir: URL) throws -> SetAside? {
        if let data = try read(from: logDir) {
            try setAside(data, holding: try? contents(of: data), in: logDir)
        }
        return unreported.withLock { $0.removeValue(forKey: logDir.standardizedFileURL.path) }
    }

    /// The jobs a save has to carry over from the file it is about to replace,
    /// with that file set aside. Throws, and so stops the save, when the file
    /// may still be intact (it cannot be opened) or could not be copied.
    static func jobsToCarryOver(in logDir: URL) throws -> [[String: Any]] {
        guard let data = try read(from: logDir) else { return [] }
        let contents = try? contents(of: data)
        try setAside(data, holding: contents, in: logDir)
        return contents?.unreadableJobs ?? []
    }

    /// Every file a job that cannot be read names, under whatever key: a
    /// recording somebody may still want, so nothing may move or delete it.
    package static func filesOfUnreadableJobs(in logDir: URL) throws -> [URL] {
        guard let data = try read(from: logDir) else { return [] }
        return try contents(of: data).unreadableJobs.flatMap(fileURLs)
    }

    /// The jobs as one JSON array, followed by the carried ones as found.
    static func encode(_ jobs: [PipelineJob], carrying unreadable: [[String: Any]]) throws -> Data {
        let data = try JSONEncoder().encode(jobs)
        guard !unreadable.isEmpty, let encoded = try JSONSerialization.jsonObject(with: data) as? [Any] else { return data }
        return try JSONSerialization.data(withJSONObject: encoded + unreadable)
    }

    /// One array element, decoding to nil instead of failing the whole array.
    private struct Entry: Decodable {
        let job: PipelineJob?

        init(from decoder: any Decoder) {
            job = try? PipelineJob(from: decoder)
        }
    }

    /// Copies nobody has been told about, by log folder: a save may come before
    /// the launch asks, and makes the copy without a word.
    private static let unreported = OSAllocatedUnfairLock<[String: SetAside]>(initialState: [:])

    private static func setAside(_ data: Data, holding contents: Contents?, in logDir: URL) throws {
        guard contents?.unreadableCount != 0, try !isSetAside(data, holding: contents, in: logDir) else { return }
        let base = copyPrefix + DateFormatter.filenameStamp("yyyyMMdd-HHmmss").string(from: Date())
        var copy = logDir.appendingPathComponent(base)
        if FileManager.default.fileExists(atPath: copy.path) {
            copy = logDir.appendingPathComponent("\(base)-\(UUID().uuidString.prefix(8))")
        }
        // Like the snapshot itself: meeting titles, participants and paths.
        try FileManager.default.writeForOwnerOnly(data, to: copy)
        logger.error("Pipeline snapshot not readable in full, copied aside before it is replaced")
        let aside = SetAside(copy: copy, unreadableCount: contents?.unreadableCount)
        unreported.withLock { $0[logDir.standardizedFileURL.path] = aside }
    }

    /// Whether an earlier copy has the same bytes, or holds each of the jobs
    /// that cannot be read. The latter is the usual case: they are still in the
    /// file, next to jobs that have moved on since.
    private static func isSetAside(_ data: Data, holding contents: Contents?, in logDir: URL) throws -> Bool {
        let copies = try FileManager.default.contentsOfDirectory(at: logDir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(copyPrefix) }
            .compactMap { try? Data(contentsOf: $0) }
        if copies.contains(data) { return true }
        guard let contents, contents.unreadableJobs.count == contents.unreadableCount else { return false }
        let kept = copies.compactMap { try? Self.contents(of: $0) }.flatMap(\.unreadableJobs)
        return try Set(contents.unreadableJobs.map(comparable)).isSubset(of: kept.map(comparable))
    }

    /// The same bytes for the same content, whatever the order of its keys.
    private static func comparable(_ job: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: job, options: .sortedKeys)
    }

    private static let copyPrefix = "\(snapshotFilename).corrupt-"

    private static func fileURLs(in value: Any) -> [URL] {
        switch value {
        case let text as String: text.hasPrefix("file:") ? URL(string: text).map { [$0] } ?? [] : []
        case let list as [Any]: list.flatMap(fileURLs)
        case let object as [String: Any]: object.values.flatMap(fileURLs)
        default: []
        }
    }
}
