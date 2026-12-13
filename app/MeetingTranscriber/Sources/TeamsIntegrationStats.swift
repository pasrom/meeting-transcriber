import Foundation

/// Read-only, bounded summary. Never displays meeting titles, names or speech.
struct TeamsIntegrationStats: Sendable {
    struct Session: Sendable, Equatable {
        let date: Date
        let samples: Int
        let complete: Int
        let muteKnown: Int
        let unique: Int
        let captionScans: Int
        let nonempty: Int
        let speakers: Int
        let titleVerified: Bool
    }

    struct Correlation: Sendable, Equatable {
        let date: Date
        let eligible: Int
        let captions: Int
        let matched: Int
        let direct: Int
        let inferred: Int
        let namedSpeakers: Int
        let knownConflicts: Int
    }

    let session: Session?
    let correlation: Correlation?
    let correlationStatus: String

    private struct Report: Decodable {
        struct Match: Decodable {
            let speaker: String
            let method: String?
        }
        let version: Int
        let eligibleLines: Int
        let observedCaptions: Int
        let matches: [Match]
        let conflictingKnown: Int?
    }

    static var logDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/MeetingTranscriber/Diagnostics", isDirectory: true)
    }

    /// Ignore incomplete lines and reject malformed summaries rather than
    /// interpreting absent counters as successful scans.
    static func parseSession(_ text: String) -> Session? {
        let formatter = ISO8601DateFormatter()
        for line in text.split(separator: "\n").reversed() {
            let tokens = line.split(separator: " ")
            guard tokens.count >= 4, tokens[1] == "context", tokens[2] == "SESSION_END",
                  let date = formatter.date(from: String(tokens[0])) else { continue }
            var fields: [String: String] = [:]
            for token in tokens.dropFirst(3) {
                let parts = token.split(separator: "=", maxSplits: 1)
                if parts.count == 2 { fields[String(parts[0])] = String(parts[1]) }
            }
            guard let samples = fields["samples"].flatMap(Int.init), samples >= 0,
                  let complete = fields["complete"].flatMap(Int.init), (0...samples).contains(complete),
                  let mute = fields["muteKnown"].flatMap(Int.init), (0...samples).contains(mute),
                  let unique = fields["unique"].flatMap(Int.init), (0...samples).contains(unique),
                  let captions = fields["captionsAvailable"].flatMap(Int.init), (0...samples).contains(captions),
                  let nonempty = fields["nonempty"].flatMap(Int.init), (0...captions).contains(nonempty),
                  let speakers = fields["speakers"].flatMap(Int.init), speakers >= 0,
                  let verified = fields["titleVerified"], verified == "true" || verified == "false" else { continue }
            return Session(date: date, samples: samples, complete: complete, muteKnown: mute,
                           unique: unique, captionScans: captions, nonempty: nonempty,
                           speakers: speakers, titleVerified: verified == "true")
        }
        return nil
    }

    static func parseCorrelation(_ data: Data, date: Date) -> Correlation? {
        guard let report = try? JSONDecoder().decode(Report.self, from: data),
              report.version == 2, report.eligibleLines >= 0, report.observedCaptions >= 0 else { return nil }
        return Correlation(date: date, eligible: report.eligibleLines, captions: report.observedCaptions,
                           matched: report.matches.count,
                           direct: report.matches.filter { $0.method == "direct" }.count,
                           inferred: report.matches.filter { $0.method == "cluster" }.count,
                           namedSpeakers: Set(report.matches.map(\.speaker)).count,
                           knownConflicts: report.conflictingKnown ?? 0)
    }

    private static func readBounded(_ url: URL, maxBytes: Int) -> Data? {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              values.isRegularFile == true, values.isSymbolicLink != true,
              let size = values.fileSize, size > 0, size <= maxBytes,
              let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: maxBytes + 1), data.count <= maxBytes else { return nil }
        return data
    }

    static func load(outputDirectory: URL, diagnosticsDirectory: URL = logDirectory) -> Self {
        let current = diagnosticsDirectory.appendingPathComponent("teams-reliability.log")
        let previous = diagnosticsDirectory.appendingPathComponent("teams-reliability.previous.log")
        let session = [current, previous].compactMap { url -> Session? in
            guard let data = readBounded(url, maxBytes: 2 * 1024 * 1024),
                  let text = String(data: data, encoding: .utf8) else { return nil }
            return parseSession(text)
        }.max { $0.date < $1.date }

        // The report may belong to a different meeting: it is deliberately
        // displayed separately, with its own file modification timestamp.
        #if os(macOS)
        let accessed = outputDirectory.startAccessingSecurityScopedResource()
        defer { if accessed { outputDirectory.stopAccessingSecurityScopedResource() } }
        #endif
        let protocols = outputDirectory.appendingPathComponent("protocols", isDirectory: true)
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: protocols,
                    includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]) else {
            return Self(session: session, correlation: nil, correlationStatus: "Output folder unavailable.")
        }
        let latest = files.compactMap { url -> (url: URL, date: Date)? in
            guard url.lastPathComponent.hasSuffix("_correlation.json"),
                  let values = try? url.resourceValues(forKeys: keys),
                  values.isRegularFile == true, values.isSymbolicLink != true,
                  let date = values.contentModificationDate else { return nil }
            return (url, date)
        }.max { $0.date < $1.date }
        guard let latest else {
            return Self(session: session, correlation: nil, correlationStatus: "No correlation report yet.")
        }
        guard let data = readBounded(latest.url, maxBytes: 16 * 1024 * 1024),
              let report = parseCorrelation(data, date: latest.date) else {
            return Self(session: session, correlation: nil, correlationStatus: "Latest report is unreadable, unsupported or too large.")
        }
        return Self(session: session, correlation: report, correlationStatus: "Available")
    }
}
