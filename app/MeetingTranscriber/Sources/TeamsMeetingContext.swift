import Foundation
import os.log

// Session-local metadata only. Never copy a chat window's title or navigation rows.
struct TeamsAXDiagnostics: Codable, Sendable {
    var samples = 0
    var completeScans = 0
    var muteKnownScans = 0
    var uniqueMeetingScans = 0
    var captionAvailableScans = 0
    var nonemptyCaptionScans = 0
    var maxWindows = 0
    var maxScanMilliseconds = 0
    var verifiedTitleChanges = 0
    var titleVerified = false
    var observedSpeakerCount = 0
    var participantSource = "unavailable"
}

@MainActor
final class TeamsMeetingContext {
    static let fallbackTitle = "Microsoft Teams Meeting"
    private(set) var verifiedTitle: String?
    private var candidate: String?
    private var streak = 0
    private var previousCaptions: [TeamsCaption]?
    private var speakers = Set<String>()
    private var diagnostics = TeamsAXDiagnostics()
    private var previousStatus = ""
    private var lastLog = -100.0

    init() { TeamsReliabilityLog.write("context SESSION_START") }

    var participantSuggestions: [String] { speakers.sorted() }

    // Do not infer the tenant/account from an unrelated window. Unverified
    // titles deliberately fall back to manual classification downstream.
    static func usefulTitle(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let title = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, title.count <= 500,
              !title.contains(where: { $0.isNewline || $0.isASCII && $0.asciiValue.map { $0 < 32 } == true }) else { return nil }
        let head = title.components(separatedBy: " | ").first?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        let generic = ["", "teams", "microsoft teams", "microsoft teams meeting", "meeting", "chat", "calendar", "calls", "activity", "copilot", "quick views", "favorites", "teams and channels", "people", "settings", "notifications"]
        guard !generic.contains(head) else { return nil }
        return title
    }

    /// Returns a new title only after three consecutive, complete observations.
    /// A failed scan during the end-of-call grace period does not erase it.
    @discardableResult
    func observe(_ snapshot: TeamsAXSnapshot) -> String? {
        diagnostics.samples += 1
        if snapshot.scanComplete { diagnostics.completeScans += 1 }
        if snapshot.muted != nil { diagnostics.muteKnownScans += 1 }
        if snapshot.scanComplete && snapshot.meetingWindows == 1 { diagnostics.uniqueMeetingScans += 1 }
        if let captions = snapshot.captions {
            diagnostics.captionAvailableScans += 1
            if !captions.isEmpty { diagnostics.nonemptyCaptionScans += 1 }
            // The first visible caption history may predate this recording.
            // Only changed/new captions are evidence of observed speakers.
            if let previousCaptions {
                for caption in captions where !previousCaptions.contains(caption) {
                    let name = caption.speaker.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !name.isEmpty, name.count <= 150, !name.contains(where: { $0.isNewline || $0 == ":" }),
                          !caption.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                          speakers.count < 256 else { continue }
                    speakers.insert(name)
                }
            }
            previousCaptions = captions
        } else {
            previousCaptions = nil
        }
        diagnostics.maxWindows = max(diagnostics.maxWindows, snapshot.windows)
        diagnostics.maxScanMilliseconds = max(diagnostics.maxScanMilliseconds, snapshot.elapsedMilliseconds)
        diagnostics.observedSpeakerCount = speakers.count
        diagnostics.participantSource = speakers.isEmpty ? "unavailable" : "observed_caption_speakers"

        var changed: String?
        if snapshot.scanComplete, snapshot.meetingWindows == 1, let title = Self.usefulTitle(snapshot.meetingTitle) {
            if candidate == title { streak = min(3, streak + 1) }
            else { candidate = title; streak = 1 }
            if streak == 3, verifiedTitle != title {
                verifiedTitle = title
                diagnostics.titleVerified = true
                diagnostics.verifiedTitleChanges += 1
                changed = title
                TeamsReliabilityLog.write("context TITLE_VERIFIED changes=\(diagnostics.verifiedTitleChanges)")
            }
        } else { candidate = nil; streak = 0 }

        let status = "\(snapshot.reason) unique=\(snapshot.meetingWindows) captionsAvailable=\(snapshot.captions != nil)"
        let now = ProcessInfo.processInfo.systemUptime
        if status != previousStatus || now - lastLog >= 20 {
            TeamsReliabilityLog.write("context \(status) windows=\(snapshot.windows) nodes=\(snapshot.nodes) matches=\(snapshot.matches) elapsedMs=\(snapshot.elapsedMilliseconds) captionGroups=\(snapshot.captionGroups) captionCount=\(snapshot.captions?.count ?? 0)")
            previousStatus = status; lastLog = now
        }
        return changed
    }

    func finish() -> TeamsAXDiagnostics {
        TeamsReliabilityLog.write("context SESSION_END samples=\(diagnostics.samples) complete=\(diagnostics.completeScans) muteKnown=\(diagnostics.muteKnownScans) unique=\(diagnostics.uniqueMeetingScans) captionsAvailable=\(diagnostics.captionAvailableScans) nonempty=\(diagnostics.nonemptyCaptionScans) titleVerified=\(diagnostics.titleVerified) speakers=\(diagnostics.observedSpeakerCount)")
        return diagnostics
    }
}

/// Private, bounded diagnostics. Callers must pass only technical event names,
/// booleans, counters and allowlisted UI-control labels; never meeting content.
enum TeamsReliabilityLog {
    private static let queue = DispatchQueue(label: "com.meetingtranscriber.teams-reliability-log")
    private static let logger = Logger(subsystem: "com.meetingtranscriber", category: "TeamsReliabilityLog")

    nonisolated static func write(_ message: String) {
        queue.async {
            do {
                let fm = FileManager.default
                guard let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
                let dir = support.appendingPathComponent("MeetingTranscriber/Diagnostics", isDirectory: true)
                try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
                let file = dir.appendingPathComponent("teams-reliability.log")
                let old = dir.appendingPathComponent("teams-reliability.previous.log")
                let limit: UInt64 = 1_048_576
                let line = Data((ISO8601DateFormatter().string(from: Date()) + " " + message + "\n").utf8)
                if fm.fileExists(atPath: file.path) {
                    let attrs = try fm.attributesOfItem(atPath: file.path)
                    let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
                    if size + UInt64(line.count) > limit {
                        if fm.fileExists(atPath: old.path) { try fm.removeItem(at: old) }
                        try fm.moveItem(at: file, to: old)
                    }
                }
                if !fm.fileExists(atPath: file.path) {
                    guard fm.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { return }
                }
                try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
                let handle = try FileHandle(forWritingTo: file)
                defer { try? handle.close() }
                _ = try handle.seekToEnd()
                try handle.write(contentsOf: line)
            } catch {
                logger.error("Unable to write private Teams diagnostics")
            }
        }
    }
}
