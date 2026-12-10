import Audio
import AVFoundation
import Core
import Foundation

/// The YAML block "Add YAML frontmatter" puts above the meeting notes in the
/// local file. Every value comes from the job, never from the model, and a key
/// whose value the app does not know is left out.
struct MeetingNotesFrontmatter {
    let start: Date?
    let durationSeconds: TimeInterval?
    let app: String?
    let speakers: [String]

    /// The app names jobs get when no meeting app is behind them: an imported
    /// file, notes from a transcript, a recovered recording, a microphone-only
    /// recording.
    static let placeholderAppNames: Set<String> = [
        "File", "Transcript", "Unknown", ManualRecordingInfo.microphoneAppName,
    ]

    /// The block and the blank line after it, or nil when no key is known.
    func block(in timeZone: TimeZone = .current) -> String? {
        var lines: [String] = []
        if let start {
            lines.append("date: \(Self.format(start, "yyyy-MM-dd", timeZone))")
            lines.append("start: \"\(Self.format(start, "HH:mm", timeZone))\"")
        }
        if let durationSeconds {
            lines.append("duration_minutes: \(max(1, Int((durationSeconds / 60).rounded())))")
        }
        if let app, !Self.placeholderAppNames.contains(app) {
            lines.append("app: \(Self.quoted(app))")
        }
        let names = Set(NotionTagFilter.confirmedNames(speakers)).sorted()
        if !names.isEmpty {
            lines.append("speakers:")
            lines += names.map { "  - \(Self.quoted($0))" }
        }
        guard !lines.isEmpty else { return nil }
        return "---\n" + lines.joined(separator: "\n") + "\n---\n\n"
    }

    /// `markdown` without a frontmatter block at its very start.
    static func removing(from markdown: String) -> String {
        guard markdown.hasPrefix("---\n"),
              let end = markdown.range(of: "\n---\n", range: markdown.index(markdown.startIndex, offsetBy: 3) ..< markdown.endIndex)
        else { return markdown }
        return String(markdown[end.upperBound...].drop(while: \.isNewline))
    }

    /// Length of the audio file in seconds, nil when it cannot be opened.
    static func audioDuration(of url: URL) -> TimeInterval? {
        guard let file = try? AVAudioFile(forReading: url), file.processingFormat.sampleRate > 0 else { return nil }
        return Double(file.length) / file.processingFormat.sampleRate
    }

    private static func format(_ date: Date, _ pattern: String, _ timeZone: TimeZone) -> String {
        let formatter = DateFormatter.filenameStamp(pattern)
        formatter.timeZone = timeZone
        return formatter.string(from: date)
    }

    /// A YAML double-quoted scalar, so a name is always read as text.
    private static func quoted(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\\": out += "\\\\"
            case "\"": out += "\\\""
            case "\n": out += "\\n"
            case "\t": out += "\\t"
            case _ where scalar.value < 0x20 || (0x7F ... 0x9F).contains(scalar.value): out += String(format: "\\x%02X", scalar.value)
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out + "\""
    }
}

extension MeetingNotesFrontmatter {
    /// Reads the audio's length off the main actor: an imported file can be on
    /// a slow volume. A picked transcript (`notesBasename`) gives no start: the
    /// stamp in its name is the time of import when it came from an import.
    init(job: PipelineJob, speakerNames: [String]) async {
        let audio = job.mixPath ?? job.appPath ?? job.micPath
        await self.init(
            start: job.notesBasename == nil ? job.meetingStartTime : nil,
            durationSeconds: Task.detached { audio.flatMap(Self.audioDuration(of:)) }.value,
            app: job.appName,
            speakers: speakerNames,
        )
    }
}
