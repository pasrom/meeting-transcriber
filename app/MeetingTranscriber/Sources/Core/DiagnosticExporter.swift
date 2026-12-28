import Foundation

/// Reads recent diagnostic-log entries for the app's subsystems and writes them
/// to a shareable `.log` file with a header describing the app build state.
/// Used by Settings → Diagnostics → "Export Diagnostics…".
///
/// Source preference: the daily `PersistentDiagnosticLog` files of the window
/// when they have an entry inside it. The file's day is UTC, so a window
/// shortly after midnight UTC spans two of them. Otherwise the lines
/// `DiagnosticLogStore` holds in memory, and when there are none either, a
/// notice saying so. The unified log is not a source: a standard user on
/// macOS 26 cannot open `OSLogStore`, and the store records the same lines.
package enum DiagnosticExporter {
    /// Bundle of identity fields stamped into the export header. Keeps the
    /// `export(...)` parameter count manageable.
    package struct HeaderInfo {
        let appVersion: String
        let commit: String
        let macOSVersion: String
        let settings: [String: String]

        package init(appVersion: String, commit: String, macOSVersion: String, settings: [String: String]) {
            self.appVersion = appVersion
            self.commit = commit
            self.macOSVersion = macOSVersion
            self.settings = settings
        }
    }

    /// Shared formatter — `ISO8601DateFormatter` init is non-trivial.
    /// `nonisolated(unsafe)`: thread-safe for read-only use since macOS 10.9
    /// despite not being formally `Sendable`.
    nonisolated(unsafe) private static let formatter = ISO8601DateFormatter()

    /// Length of the timestamp the persistent diagnostic log puts at the start
    /// of every entry: `2026-11-09 08:00:00.530686+0100`.
    private static let lineStampLength = 31

    /// Cached `DateFormatter` for that prefix. Reused for every line in
    /// `readExcerpt`'s filter loop: at thousands of lines the per-call
    /// allocation cost matters. Locale-pinned to `en_US_POSIX` so the fixed
    /// format parses the same under any user locale; the offset is in the
    /// line, so no time zone is assumed.
    private static let lineStampFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd HH:mm:ss.SSSSSSZ"
        fmt.locale = Locale(identifier: "en_US_POSIX")
        return fmt
    }()

    /// Build the header that prefixes every exported diagnostic file.
    /// Pure function — settings dict is stringified verbatim into `key=value`
    /// pairs, sorted alphabetically for deterministic output. No PII is
    /// expected in `settings` (UI flags only).
    static func makeHeader(
        appVersion: String,
        commit: String,
        macOSVersion: String,
        settings: [String: String],
    ) -> String {
        let pairs = settings.sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: " ")
        let timestamp = formatter.string(from: Date())
        return """
        # MeetingTranscriber \(appVersion) (\(commit))
        # macOS \(macOSVersion)
        # exported_at=\(timestamp)
        # settings: \(pairs)
        # ---
        """
    }

    /// Build header from a `HeaderInfo` bundle.
    static func makeHeader(_ info: HeaderInfo) -> String {
        makeHeader(
            appVersion: info.appVersion,
            commit: info.commit,
            macOSVersion: info.macOSVersion,
            settings: info.settings,
        )
    }

    /// A source the export falls back to when the diagnostic log file has
    /// nothing for the window. `read` returns the entries from `since` on,
    /// oldest first; `name` identifies the source in the export.
    package struct LogSource: Sendable {
        let name: String
        let read: @Sendable (_ since: Date) throws -> LogReading
    }

    /// What a `LogSource` has. `newestLostDate` is the date of the newest entry
    /// it no longer has and that no file has either.
    struct LogReading: Sendable {
        var lines: [LogLine]
        var newestLostDate: Date?
    }

    /// One entry from a `LogSource`: when it was logged, the line the export
    /// writes for it, and the name of the daily file that has it too, if any.
    struct LogLine: Sendable, Equatable {
        let date: Date
        let text: String
        var file: String?
    }

    /// The lines of the diagnostic log file that fall inside the window.
    /// `entryCount` counts only the lines that start an entry; `lines` also
    /// holds their continuation lines and any prelude before the first entry.
    struct FileExcerpt {
        var lines: [Substring]
        var entryCount: Int
        /// Why one of the window's files is missing from `lines`.
        var readError: (any Error)?
        /// Names of the files that were read.
        var files: Set<String> = []

        /// Why the files are not the export's source, nil when they are.
        fileprivate var shortfall: FileShortfall? {
            if entryCount > 0 { return nil }
            if let readError { return .unreadable(readError) }
            return files.isEmpty ? .missing : .nothingInWindow(prelude: lines)
        }
    }

    /// Why the diagnostic log files are not the export's source.
    fileprivate enum FileShortfall {
        /// Readable, with no entry inside the window. `prelude` is whatever
        /// stands before the file's first entry.
        case nothingInWindow(prelude: [Substring])
        case missing
        case unreadable(any Error)
    }

    /// Reads the last `windowSeconds` of the app's own log and writes them to
    /// `outputURL`. Returns the number of entries written, from both sources: the continuation lines of a multi-line
    /// entry, the file's prelude and the notices are not counted, so 0 means
    /// the export holds no recent entry.
    ///
    /// The diagnostic log file is the source only when it has an entry inside
    /// the window; a window that began before midnight UTC is read from the
    /// file of each of its days. Its existence proves nothing: the writer
    /// creates today's file when it starts, and a launch that logged nothing
    /// recent would leave a file with nothing in the window. Otherwise the
    /// export comes from `fallback`, filtered to the window here rather than
    /// trusting the source's own starting position. An entry of `fallback`
    /// that none of the files read has, because the writer is not running or a
    /// write failed, is added to the file's entries. When neither has an
    /// entry, the export still succeeds, with a notice saying whether no
    /// entries were found or a source failed, and which. An honest empty
    /// export is more useful than an error, and unlike a header-only file it
    /// cannot pass for a full one. Only the sources' reads are classified this
    /// way: failing to write the export itself throws.
    package static func export(
        to outputURL: URL,
        info: HeaderInfo,
        windowSeconds: TimeInterval = 1800,
        logDirectory: URL = PersistentDiagnosticLog.logDirectory,
        fallback: LogSource = .memory(of: .shared),
        now: Date = Date(),
    ) throws -> Int {
        DiagnosticLogStore.shared.flush()
        let cutoff = now.addingTimeInterval(-windowSeconds)
        let files = PersistentDiagnosticLog.logFileNames(from: cutoff, through: now)
            .map { logDirectory.appendingPathComponent($0) }

        // Read before the files: an entry it calls written is then in them, and
        // one logged in between can only be in the file, not in both.
        let reading = Result { try fallback.read(cutoff) }
        let excerpt = readFiles(files, cutoff: cutoff)
        let entries = ((try? reading.get())?.lines ?? []).filter { line in
            line.date >= cutoff && !(line.file.map(excerpt.files.contains) ?? false)
        }
        let lostNotice = (try? reading.get())?.newestLostDate.flatMap { lost in
            lost >= cutoff
                ? "# Some older lines of that window may not have been written to the file and are no longer in memory."
                : nil
        }

        guard let shortfall = excerpt.shortfall else {
            var sections = [lostNotice].compactMap(\.self)
            if let error = excerpt.readError {
                sections.append("# Part of the diagnostic log could not be read (\(errorCode(error))).")
            }
            sections.append(excerpt.lines.joined(separator: "\n"))
            if !entries.isEmpty {
                if excerpt.lines.last?.isEmpty == true { sections[sections.count - 1].removeLast() }
                sections.append(
                    "# The diagnostic log file does not have the entries below, which can lie between those above in time; they are from \(fallback.name).",
                )
                sections.append(entries.map(\.text).joined(separator: "\n"))
            }
            try write(body: sections.joined(separator: "\n"), info: info, to: outputURL)
            return excerpt.entryCount + entries.count
        }

        // Notice first, then the file's prelude (it may say why the file has
        // nothing recent), then the fallback's entries.
        var sections = [lostNotice].compactMap(\.self)
        if entries.isEmpty {
            sections.append(notice(
                file: shortfall, fallback: fallback.name, result: reading, windowSeconds: windowSeconds,
            ))
        } else if case let .unreadable(error) = shortfall {
            sections.append(
                "# The diagnostic log file could not be read (\(errorCode(error))); "
                    + "the entries below are from \(fallback.name).",
            )
        } else if case .nothingInWindow = shortfall {
            // Without this line the body would not show that the persistent
            // file was bypassed, which is the state worth noticing.
            sections.append(
                "# The diagnostic log file has no entry in that window; "
                    + "the entries below are from \(fallback.name).",
            )
        } else {
            sections.append(
                "# There is no diagnostic log file for that window; "
                    + "the entries below are from \(fallback.name).",
            )
        }
        if case let .nothingInWindow(prelude) = shortfall, prelude.contains(where: { !$0.allSatisfy(\.isWhitespace) }) {
            sections.append("# The diagnostic log file, before its first entry:\n" + prelude.joined(separator: "\n"))
        }
        if !entries.isEmpty {
            sections.append(entries.map(\.text).joined(separator: "\n"))
        }
        try write(body: sections.joined(separator: "\n"), info: info, to: outputURL)
        return entries.count
    }

    /// The window's files, oldest first, as one source.
    /// A file that cannot be read does not cost the entries of the others.
    /// A file set aside as the earlier part between two of these reads is missed;
    /// that takes a full file at that very moment, and is accepted.
    private static func readFiles(_ urls: [URL], cutoff: Date) -> FileExcerpt {
        let present = urls.filter { FileManager.default.fileExists(atPath: $0.path) }
        var all = FileExcerpt(lines: [], entryCount: 0)
        for url in present {
            do {
                let excerpt = try readExcerpt(of: url, cutoff: cutoff)
                // The empty piece after a file's final newline would put a
                // blank line between two files.
                if all.lines.last?.isEmpty == true { all.lines.removeLast() }
                all.lines += excerpt.lines
                all.entryCount += excerpt.entryCount
                all.files.insert(url.lastPathComponent)
            } catch {
                all.readError = error
            }
        }
        return all
    }

    /// One line saying why the export has no recent entries: "no entries
    /// were found" when both sources answered, "could not be read" when one
    /// of them failed, with each source's part either way. An empty answer
    /// is not proof that the app logged nothing, so the line does not say so.
    private static func notice(
        file: FileShortfall, fallback name: String, result: Result<LogReading, any Error>, windowSeconds: TimeInterval,
    ) -> String {
        var failed = false
        let filePart: String
        switch file {
        case .nothingInWindow:
            filePart = "the diagnostic log file has no entry in that window"

        case .missing:
            filePart = "there is no diagnostic log file for that window"

        case let .unreadable(error):
            failed = true
            filePart = "the diagnostic log file could not be read (\(errorCode(error)))"
        }
        let fallbackPart: String
        switch result {
        case .success:
            fallbackPart = "\(name) returned no entries"

        case let .failure(error):
            failed = true
            fallbackPart = "\(name) failed (\(errorCode(error)))"
        }
        let window = describe(windowSeconds)
        let lead = failed
            ? "# No recent log entries could be read for the last \(window): "
            : "# No log entries were found for the last \(window): "
        return lead + "\(filePart), and \(fallbackPart)."
    }

    /// An error as its domain and code only. The description is left out on
    /// purpose: it can carry a file path, and with it the user name. Also
    /// used by the debug `GET /log` route.
    package static func errorCode(_ error: any Error) -> String {
        let nsError = error as NSError
        return "error domain \(nsError.domain), code \(nsError.code)"
    }

    /// `1800` as "30 minutes", for the notice.
    private static func describe(_ windowSeconds: TimeInterval) -> String {
        let minutes = max(1, Int((windowSeconds / 60).rounded()))
        return minutes == 1 ? "minute" : "\(minutes) minutes"
    }

    /// Header, then `body`. The body is joined by the caller straight from
    /// its lines, so a large file source is not copied line by line.
    private static func write(body: String, info: HeaderInfo, to outputURL: URL) throws {
        try (makeHeader(info) + "\n" + body).write(to: outputURL, atomically: true, encoding: .utf8)
    }

    /// Reads the persistent diagnostic-log file and keeps the lines that fall
    /// inside the window starting at `cutoff`. Throws only when the file
    /// cannot be read; invalid UTF-8 is decoded lossily.
    static func readExcerpt(of sourceFile: URL, cutoff: Date) throws -> FileExcerpt {
        // A concurrent append can leave a multi-byte character split at the
        // end of a read. That decodes lossily rather than discarding the
        // file; only an I/O error throws. The strict
        // `String(contentsOf:encoding:)` reports such a file as corrupt.
        // Mapped, so the bytes are not held on the heap next to the decoded
        // string. Lossy on purpose, hence not the failable initializer.
        // swiftlint:disable:next optional_data_string_conversion
        let raw = try String(decoding: Data(contentsOf: sourceFile, options: .mappedIfSafe), as: UTF8.self)
        // omittingEmptySubsequences: false so blank lines in the source are
        // preserved verbatim — they may be intentional separators in the
        // diagnostic log and dropping them changes the file shape.
        // Empty source short-circuits to no body lines (split would otherwise
        // return [""] for the empty string).
        //
        // Only a line that starts an entry carries a timestamp. Lines without
        // one (continuation lines of a multi-line message, blanks) belong to
        // the entry before them and share its fate; anything before the first
        // entry is prelude and is kept.
        guard !raw.isEmpty else { return FileExcerpt(lines: [], entryCount: 0) }
        var keepingEntry = true
        var kept: [Substring] = []
        var entryCount = 0
        for line in raw.split(separator: "\n", omittingEmptySubsequences: false) {
            if let lineDate = parseLineDate(line) {
                keepingEntry = lineDate >= cutoff
                if keepingEntry { entryCount += 1 }
            }
            if keepingEntry { kept.append(line) }
        }
        return FileExcerpt(lines: kept, entryCount: entryCount)
    }

    /// Parses the timestamp that starts an entry in the persistent diagnostic
    /// log (`yyyy-MM-dd HH:mm:ss.SSSSSS+ZZZZ`). Returns nil for lines without
    /// it, such as the continuation lines of a multi-line message.
    static func parseLineDate(_ line: some StringProtocol) -> Date? {
        // An entry starts with a digit; this skips the formatter for the
        // common non-entry lines without building a prefix string.
        guard let first = line.first, first.isASCII, first.isNumber else { return nil }
        let prefix = line.prefix(lineStampLength)
        guard prefix.count == lineStampLength else { return nil }
        return lineStampFormatter.date(from: String(prefix))
    }
}

extension DiagnosticExporter.LogSource {
    /// The production fallback: what this process logged, as the file would
    /// have it.
    static func memory(of store: DiagnosticLogStore) -> Self {
        Self(name: "the running app's memory", read: store.fileLines(since:))
    }
}
