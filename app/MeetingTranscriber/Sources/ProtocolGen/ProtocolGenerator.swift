import Core
import Foundation
import os.log

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "ProtocolGenerator")

/// Abstraction for protocol generation, enabling mock injection in tests.
package protocol ProtocolGenerating {
    /// `title` is the meeting's own title, nil when the job only has one the
    /// app made up (`PipelineJob.promptTitle`).
    func generate(
        transcript: String, title: String?, diarized: Bool, meetingStartTime: Date?, instructions: ProtocolInstructions,
    ) async throws -> String
}

/// What a job asks the provider for beyond the transcript: the text of its
/// meeting-notes template.
///
/// The text still carries its `{LANGUAGE}` / `{MEETING_DATE}` /
/// `{MEETING_TIME}` placeholders; `ProtocolGenerator.buildSystemPrompt` fills
/// them in. A type of its own rather than a bare string, so a provider is
/// handed what to ask for instead of reading a prompt file itself.
package struct ProtocolInstructions: Equatable {
    let template: String
    /// The date a picked transcript's name starts with, when nothing says when
    /// the meeting was: it may be the day of the import.
    package var fileNameDate: Date?
}

/// Shared protocol utilities: prompts, file operations, and error types.
package enum ProtocolGenerator {
    struct MeetingPromptMetadata: Equatable {
        let date: String
        let time: String
    }

    static let unknownMeetingMetadata = "Unknown"

    /// Asks for the `[MM:SS]` of the structure. A template that holds these words
    /// gets the times in its notes checked (`ProtocolInstructions.checkingTimes`).
    static let timesRule = """
    In Decisions and Tasks, end each decision and each task description with the time of the
    transcript line it comes from, copied exactly from the start of that line, in square
    brackets. Give no time when no line fits. Write times nowhere else.
    """

    static let protocolPrompt = """
    You are a professional meeting minute taker.
    Create a structured meeting protocol in {LANGUAGE} from the following transcript.

    Return ONLY the finished Markdown document - no explanations, no introduction,
    no comments before or after.

    Use exactly this structure:

    # Meeting Protocol - [Meeting Title]
    **Date:** {MEETING_DATE}
    **Time:** {MEETING_TIME}

    ---

    ## Summary
    [3-5 sentence summary of the meeting]

    ## Participants
    - [Name 1]
    - [Name 2]

    ## Topics Discussed

    ### [Topic 1]
    [What was discussed]

    ### [Topic 2]
    [What was discussed]

    ## Decisions
    - [Decision 1] [MM:SS]
    - [Decision 2] [MM:SS]

    ## Tasks
    | Task | Responsible | Deadline | Priority |
    |------|-------------|----------|----------|
    | [Description] [MM:SS] | [Name] | [Date or open] | 🔴 high / 🟡 medium / 🟢 low |

    ## Open Questions
    - [Question 1]
    - [Question 2]

    \(timesRule)

    Do NOT include the full transcript in the output.

    ---
    Transcript:
    """

    /// Added when the transcript's lines name their speakers. Describes the lines
    /// of `[TimestampedSegment].transcriptText` and the labels `DiarizationProcess`
    /// and `SpeakerKey` write.
    static let diarizationNote = """
    \n
    Note: Each line of the transcript reads "[MM:SS] Speaker: text". The label between \
    the timestamp and the first colon says who is speaking:
    - A name: a recognized or named speaker
    - SPEAKER_0, SPEAKER_1, ...: speakers told apart but not named. A leading R_ means \
    heard in the call audio, M_ heard on the local microphone: R_SPEAKER_0 and \
    M_SPEAKER_0 are two people.
    - Me: the person who recorded the meeting
    - Remote: the other participants, not told apart; it can be several people
    - UNKNOWN: a speaker that was not identified

    Unless the instructions above say otherwise, name people by these labels, written \
    as they stand in the transcript, so that a reader can find the line again. A label \
    says only who spoke the line: do not credit a line to another speaker. It does not \
    say who owns a task: a task can be given to someone else, or have no owner. This \
    note changes how people are named, not what the notes contain: keep every decision, \
    task and open question the instructions above ask for, also a task without an owner, \
    and mark a missing owner as open.


    """

    /// Replaces supported protocol-prompt variables with meeting-specific values.
    ///
    /// Dates and times use stable, locale-independent formats so users can
    /// reliably instruct their LLMs to resolve relative time expressions. When
    /// a recording has no captured start time (for example, an import), the
    /// date and time variables resolve to `Unknown` rather than processing time.
    static func applyVariables(
        _ prompt: String,
        language: String,
        metadata: MeetingPromptMetadata?,
    ) -> String {
        prompt
            .replacingOccurrences(of: "{LANGUAGE}", with: language)
            .replacingOccurrences(of: "{MEETING_DATE}", with: metadata?.date ?? unknownMeetingMetadata)
            .replacingOccurrences(of: "{MEETING_TIME}", with: metadata?.time ?? unknownMeetingMetadata)
    }

    /// Build the system prompt from an optional authoritative meeting-time context,
    /// the job's template with variables replaced, and optional `diarizationNote`.
    /// Imports and recovery jobs have no reliable meeting start and therefore
    /// receive no authoritative time anchor; a date that only the name of a
    /// picked transcript gives is passed on as that. Excludes the transcript itself:
    /// callers append or attach it as they see fit.
    static func buildSystemPrompt(
        diarized: Bool,
        language: String,
        meetingStartTime: Date?,
        instructions: ProtocolInstructions,
        title: String? = nil,
        timeZone: TimeZone = .autoupdatingCurrent,
    ) -> String {
        let metadata = meetingStartTime.map { meetingMetadata(for: $0, timeZone: timeZone) }
        let fileNameDate = metadata == nil ? instructions.fileNameDate.map { meetingMetadata(for: $0, timeZone: timeZone).date } : nil
        let context = meetingTimeContext(metadata: metadata, fileNameDate: fileNameDate, title: promptTitle(from: title))
        var prompt = context + applyVariables(
            instructions.template,
            language: language,
            metadata: metadata,
        )
        if diarized { prompt += diarizationNote }
        return prompt
    }

    static func meetingMetadata(
        for meetingStartTime: Date,
        timeZone: TimeZone = .autoupdatingCurrent,
    ) -> MeetingPromptMetadata {
        let dateFormatter = DateFormatter.filenameStamp("yyyy-MM-dd")
        dateFormatter.timeZone = timeZone
        let timeFormatter = DateFormatter.filenameStamp("HH:mm")
        timeFormatter.timeZone = timeZone
        return MeetingPromptMetadata(
            date: dateFormatter.string(from: meetingStartTime),
            time: timeFormatter.string(from: meetingStartTime),
        )
    }

    private static func meetingTimeContext(metadata: MeetingPromptMetadata?, fileNameDate: String?, title: String?) -> String {
        let titleLines = title.map { ["Title: \"\($0)\""] } ?? []
        // The title is text someone else chose: it follows the block that calls
        // the date and time authoritative instead of standing inside it.
        let lines: [String] = if let metadata {
            [
                "Date: \(metadata.date)",
                "Time: \(metadata.time)",
                "The date and time above are authoritative. Interpret relative time expressions",
                "in the transcript relative to this meeting date. Do not rely on the model's",
                "assumed current date.",
            ] + titleLines
        } else if let fileNameDate {
            [
                "Date in the file name: \(fileNameDate)",
                "It is not known when the meeting took place. The date above comes from the name of the",
                "transcript file and may be the day the recording was imported. Take it for the meeting's",
                "date only if the transcript confirms it, and never mention the file name or this remark",
                "in the notes or their title. Keep relative time expressions as they were said instead of",
                "turning them into dates. Do not rely on the model's assumed current date.",
            ] + titleLines
        } else {
            titleLines
        }
        guard !lines.isEmpty else { return "" }
        return (["Meeting metadata:"] + lines).joined(separator: "\n") + "\n\n"
    }

    // MARK: - File Operations

    /// Save a transcript to a text file.
    ///
    /// `basename` is the job's precomputed, meeting-start-anchored stem (shared
    /// with the protocol and audio artifacts); the `.txt` extension is appended.
    ///
    /// Opens no security scope: `PipelineQueue` holds it on the output root
    /// (see `SecurityScopeAccess`).
    ///
    /// - Returns: URL of the saved file
    package static func saveTranscript(_ text: String, basename: String, dir: URL) throws -> URL {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("\(basename).txt")
        // Transcripts contain verbatim meeting speech.
        try FileManager.default.writeForOwnerOnly(text, to: url)
        logger.info("Transcript saved: \(url.lastPathComponent, privacy: .private)")
        return url
    }

    /// Save a protocol to a Markdown file.
    ///
    /// `basename` is the job's precomputed, meeting-start-anchored stem (shared
    /// with the transcript and audio artifacts); the `.md` extension is appended.
    ///
    /// Opens no security scope, as for `saveTranscript`.
    ///
    /// - Returns: URL of the saved file
    package static func saveProtocol(_ markdown: String, basename: String, dir: URL) throws -> URL {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("\(basename).md")
        // Protocol markdown summarises the meeting.
        try FileManager.default.writeForOwnerOnly(markdown, to: url)
        logger.info("Protocol saved: \(url.lastPathComponent, privacy: .private)")
        return url
    }

    private static let filenameFormatter = DateFormatter.filenameStamp("yyyyMMdd_HHmm")

    /// Sanitize a title into a safe filename slug (path-traversal safe).
    /// Falls back to `"meeting"` if no allowed characters remain.
    private static let slugAllowed = CharacterSet.alphanumerics
        .union(CharacterSet(charactersIn: "-_"))

    static func sanitizeSlug(_ title: String) -> String {
        let slug = String(
            stripExistingTimestampPrefix(title)
                .lowercased()
                .replacingOccurrences(of: " ", with: "_")
                .unicodeScalars
                .filter { slugAllowed.contains($0) }
                .map(Character.init),
        )
        return slug.isEmpty ? "meeting" : slug
    }

    /// Re-importing a previously-processed recording feeds its slug-based stem
    /// back as a title (e.g. `20260516_1319_20260503_174538`). `filename` would
    /// then prepend ANOTHER `yyyyMMdd_HHmm_` → compounding-prefix loop on every
    /// reprocess. Strip a leading `yyyyMMdd_HHmm[ss]_` so the slug stays
    /// idempotent across reprocesses.
    static func stripExistingTimestampPrefix(_ title: String) -> String {
        let patterns = [#"^\d{8}_\d{6}_"#, #"^\d{8}_\d{4}_"#]
        var result = title
        // Apply repeatedly — input may already contain multiple compounded layers
        // from earlier buggy runs; one call should normalize the worst case.
        var changed = true
        while changed {
            changed = false
            for pattern in patterns {
                if let range = result.range(of: pattern, options: .regularExpression) {
                    result.removeSubrange(range)
                    changed = true
                }
            }
        }
        return result.isEmpty ? title : result
    }

    /// Build a filesystem basename: `{yyyyMMdd_HHmm}_{slug}[_{shortID}]`.
    ///
    /// The timestamp is anchored on `startTime` (the meeting start) so the name
    /// reflects when the meeting happened, not when the pipeline processed it.
    /// The trailing `shortID` (when non-empty) is a per-job collision guard so
    /// two same-title meetings can't clobber each other's files. Empty
    /// components are dropped, so `shortID: ""` yields the plain
    /// `{yyyyMMdd_HHmm}_{slug}` shape.
    ///
    /// The title's part is cut to `maxSlugBytes`, so every artifact name fits
    /// whatever the title. `cutsLongTitles: false` gives the name earlier
    /// versions used, to find or keep files saved under it.
    package static func basename(title: String, startTime: Date, shortID: String, cutsLongTitles: Bool = true) -> String {
        let date = filenameFormatter.string(from: startTime)
        let whole = sanitizeSlug(title)
        let slug = cutsLongTitles ? cutToMaxSlugBytes(whole) ?? "meeting" : whole
        return [date, slug, shortID].filter { !$0.isEmpty }.joined(separator: "_")
    }

    /// Generate a filename: `{yyyyMMdd_HHmm}_{slug}.{ext}`, stamped with the
    /// current time and no collision suffix. Thin wrapper over `basename`.
    static func filename(title: String, ext: String) -> String {
        "\(basename(title: title, startTime: Date(), shortID: "")).\(ext)"
    }

    /// Extract a meeting title from protocol markdown.
    ///
    /// Looks for the first top-level `#` heading. The built-in prompt asks for
    /// `# <Protocol word> - <Title>` in the protocol language, so a short label
    /// before the first dash is dropped, as is a known protocol word before a
    /// colon. Anything else is a direct title and is kept whole, including a
    /// colon or later dashes inside it.
    ///
    /// Returns `nil` if there is no usable title: no heading, a placeholder
    /// (`Untitled`, the protocol word alone), or a title still wrapped in square
    /// brackets. The model translates the template's `[Meeting Title]` into the
    /// protocol language, so no word list can cover it; a bracketed title is
    /// treated as the unfilled template and the caller keeps the timestamped name.
    package static func extractTitle(from markdown: String) -> String? {
        for line in markdown.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("# ") else { continue }
            let raw = trimmed.dropFirst(2).trimmingCharacters(in: .whitespaces)
            guard !raw.isEmpty else { continue }
            // `# Meeting Protocol -` is the label with an empty title slot, not
            // a title that happens to end in a dash.
            let header = raw.trimmingCharacters(in: CharacterSet(charactersIn: "-–—: "))
            guard !header.isEmpty else { return nil }
            // Whatever follows the first separator is the title slot of the
            // template, even when the lead-in is too long to count as a label.
            if let tail = splitHeading(header)?.rest, isBracketed(tail) { return nil }
            return validTitle(titlePart(of: header))
        }
        return nil
    }

    private static func stripEmphasis(_ text: String) -> String {
        let emphasis = CharacterSet(charactersIn: "\"'*_`“”‘’")
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: emphasis)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isBracketed(_ text: String) -> Bool {
        let stripped = stripEmphasis(text)
        return stripped.hasPrefix("[") && stripped.hasSuffix("]")
    }

    private static let dashSeparators = [" - ", " – ", " — "]

    /// A heading label before the dash ("Meeting Protocol", "Besprechungsprotokoll")
    /// is at most this many words; a longer lead-in is part of the title.
    private static let maxPrefixWords = 3

    /// The heading cut at its first separator, `nil` if it has none or nothing
    /// follows it. `isDash` tells a dash from a colon.
    private static func splitHeading(_ header: String) -> (prefix: String, rest: String, isDash: Bool)? {
        let found = (dashSeparators + [": "]).compactMap { separator in
            header.range(of: separator).map { (range: $0, isDash: separator != ": ") }
        }
        guard let first = found.min(by: { $0.range.lowerBound < $1.range.lowerBound }) else { return nil }
        let rest = header[first.range.upperBound...].trimmingCharacters(in: .whitespaces)
        guard !rest.isEmpty else { return nil }
        return (header[..<first.range.lowerBound].trimmingCharacters(in: .whitespaces), rest, first.isDash)
    }

    private static func titlePart(of header: String) -> String {
        guard let (prefix, rest, isDash) = splitHeading(header) else { return header }
        let isProtocolWord = protocolHeadingWords.contains(prefix.lowercased())
        let isShortLabel = isDash
            && !prefix.contains(":")
            && prefix.split(whereSeparator: \.isWhitespace).count <= maxPrefixWords
        return isProtocolWord || isShortLabel ? rest : header
    }

    private static func validTitle(_ raw: String) -> String? {
        let title = stripEmphasis(raw)
        if isBracketed(title) { return nil }
        let lower = title.lowercased()
        guard !title.isEmpty,
              !placeholderTitles.contains(lower),
              !protocolHeadingWords.contains(lower)
        else { return nil }
        return title
    }

    /// The word a protocol heading opens with, in the languages the Settings
    /// picker offers most. Alone it is a heading without a title.
    private static let protocolHeadingWords: Set<String> = [
        "meeting protocol", "protocol", "meeting minutes", "minutes",
        "besprechungsprotokoll", "sitzungsprotokoll", "meeting-protokoll", "protokoll",
        "protokol rapat",
    ]

    private static let placeholderTitles: Set<String> = [
        "meeting title", "title", "titel", "titel des meetings", "titel der besprechung",
        "untitled", "unbenannt", "unknown", "none", "n/a", "tbd",
    ]

    /// Longest slug a title contributes to a file name, in UTF-8 bytes. A file name holds
    /// 255 bytes on APFS, but 143 on the encrypted shares some NAS systems offer. The longest
    /// name made from a slug is a 16 kHz track while it is copied to another volume,
    /// `.<yyyyMMdd_HHmm>_<slug>_<shortID>_app_16k.wav.partial`: 44 bytes beside the slug.
    static let maxSlugBytes = 96

    /// Convert arbitrary text (e.g. an AI meeting title) to a path-safe
    /// snake_case slug: lowercase alphanumerics, every other run of characters
    /// collapsed to one underscore, no leading or trailing underscore, cut to
    /// `maxSlugBytes` on a character boundary. Returns `nil` if nothing
    /// alphanumeric remains, so the caller can keep the timestamped name rather
    /// than file every such meeting under one generic word.
    package static func toSnakeCase(_ text: String) -> String? {
        var result = ""
        var pendingSeparator = false
        for scalar in text.precomposedStringWithCanonicalMapping.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                if pendingSeparator && !result.isEmpty { result.append("_") }
                pendingSeparator = false
                result.append(String(scalar).lowercased())
            } else {
                pendingSeparator = true
            }
        }

        return cutToMaxSlugBytes(result)
    }

    /// `slug` cut to `maxSlugBytes` on a character boundary, without the
    /// underscores a cut leaves at the end. One that fits is returned as it
    /// is. Nil when nothing is left.
    private static func cutToMaxSlugBytes(_ slug: String) -> String? {
        guard slug.utf8.count > maxSlugBytes else { return slug.isEmpty ? nil : slug }
        var cut = ""
        var bytes = 0
        for character in slug {
            bytes += character.utf8.count
            guard bytes <= maxSlugBytes else { break }
            cut.append(character)
        }
        while cut.hasSuffix("_") {
            cut.removeLast()
        }
        return cut.isEmpty ? nil : cut
    }
}

package enum ProtocolError {
    #if !APPSTORE
        case cliNotFound(String)
        case cliFailed(Int, String)
        case timeout
        /// The CLI says that the answer hit the model's output limit.
        case cliAnswerCut
        /// The CLI says that transcript and answer filled the context window.
        case cliContextFull
        /// `--help` was read, did not list `--safe-mode`, and the CLI refused
        /// `--strict-mcp-config` because an enterprise MCP config is present.
        case cliNeedsSafeModeUpdate
    #endif
    case emptyProtocol
    case httpError(Int, String)
    case connectionFailed(String)
    case generationTimedOut(Int)
    /// `afterRefusal` is the server's refusal of the output cap, when the answer
    /// was then made without one.
    case protocolTruncated(afterRefusal: String? = nil)
    /// The server gave up, or the stream ended, before the text was complete.
    case generationInterrupted
    /// The model declined to write the notes, or to go on with them.
    case refused
    /// The model did not get the whole prompt; the value is the server's count of what it read.
    case promptCut(Int)
    /// The provider the user chose is one this build does not have.
    case providerUnavailable
    /// The address set for the provider is no http or https URL.
    case unusableEndpoint
    /// Another address or connection was set while the job waited for the key.
    case connectionChanged

    package var errorDescription: String? {
        switch self {
        #if !APPSTORE
            case let .cliNotFound(bin): "'\(bin)' CLI not found. Install: npm install -g @anthropic-ai/claude-code"

            case let .cliFailed(code, stderr): "Claude CLI exited with code \(code)\(stderr.isEmpty ? "" : ": \(stderr)")"

            case .timeout: "Claude CLI took too long (>10 min)"

            case .cliAnswerCut: "The Claude CLI cut the meeting notes off at the model's output limit."

            case .cliContextFull: "The transcript and the meeting notes together filled the model's context window."

            case .cliNeedsSafeModeUpdate:
                "Claude CLI is too old for this Mac's managed MCP configuration. Update the Claude CLI and try again."
        #endif

        case .emptyProtocol: "Meeting notes are empty: the provider returned no text."

        case let .httpError(code, body): "HTTP \(code)\(body.isEmpty ? "" : ": \(body)")"

        case let .connectionFailed(reason): "Connection failed: \(reason)"

        case let .generationTimedOut(seconds): "Meeting notes generation timed out after \(seconds)s. The LLM endpoint is stuck or too slow — try a smaller model or shorter context."

        case let .protocolTruncated(refusal): "Meeting notes were cut off before finishing (model hit its output/context limit). Raise the limit or shorten the transcript.\(refusal.map { " The server had refused to write as much as the app asks for: \($0)" } ?? "")"

        case .generationInterrupted: "The server stopped before the meeting notes were finished."

        case .refused: "The model declined to write the meeting notes."

        case .providerUnavailable: "The meeting notes provider chosen is not available in this version of the app."

        case .unusableEndpoint: "The endpoint is not a usable http or https URL."

        case .connectionChanged: "The connection was changed while its API key was being read, so nothing was sent."

        case let .promptCut(tokens): "The model's context window is too small for the transcript and the notes together (\(tokens) tokens read), so part of the transcript was lost. Give the model a larger context window (for Ollama, OLLAMA_CONTEXT_LENGTH)."
        }
    }
}

extension ProtocolError: LogSafeError {
    /// The messages come from the CLI or the server, never from the generated text, but
    /// the CLI's name the paths it runs with. A server may echo the request, so its body
    /// is private, on `openai_http_error`.
    package var safeLogText: String {
        if case let .httpError(status, _) = self { return "HTTP \(status)" }
        if case .protocolTruncated = self { return AppPaths.abbreviatingHome(in: Self.protocolTruncated().localizedDescription) }
        return AppPaths.abbreviatingHome(in: localizedDescription)
    }
}
