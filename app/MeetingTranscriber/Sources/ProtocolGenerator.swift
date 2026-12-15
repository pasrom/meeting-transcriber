import Foundation
import os.log

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "ProtocolGenerator")

/// Abstraction for protocol generation, enabling mock injection in tests.
protocol ProtocolGenerating {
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
struct ProtocolInstructions: Equatable {
    let template: String
}

/// Shared protocol utilities: prompts, file operations, and error types.
enum ProtocolGenerator {
    struct MeetingPromptMetadata: Equatable {
        let date: String
        let time: String
    }

    static let unknownMeetingMetadata = "Unknown"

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
    - [Decision 1]
    - [Decision 2]

    ## Tasks
    | Task | Responsible | Deadline | Priority |
    |------|-------------|----------|----------|
    | [Description] | [Name] | [Date or open] | 🔴 high / 🟡 medium / 🟢 low |

    ## Open Questions
    - [Question 1]
    - [Question 2]

    Do NOT include the full transcript in the output.

    ---
    Transcript:
    """

    static let diarizationNote = """
    \nNote: The transcript contains speaker labels in brackets. \
    Possible label formats:
    - [SPEAKER_00], [SPEAKER_01] — auto-detected speakers (use Speaker 1, Speaker 2)
    - [Me], [Roman] etc. — the local microphone user
    - [Remote] — remote participant(s) without diarization
    - [Name] — a recognized or named speaker
    Use these labels to identify participants. \
    In the Participants section, list them by name where possible. \
    In the Topics Discussed section, attribute key statements to speakers.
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
    /// receive no authoritative time anchor. Excludes the transcript itself —
    /// callers append or attach it as they see fit.
    ///
    /// With the built-in template this is byte-identical to the prompt from
    /// before templates existed.
    static func buildSystemPrompt(
        diarized: Bool,
        language: String,
        meetingStartTime: Date?,
        instructions: ProtocolInstructions,
        title: String? = nil,
        timeZone: TimeZone = .autoupdatingCurrent,
    ) -> String {
        let metadata = meetingStartTime.map { meetingMetadata(for: $0, timeZone: timeZone) }
        var prompt = meetingTimeContext(metadata: metadata, title: promptTitle(from: title)) + applyVariables(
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

    /// The meeting title as the model should see it, or `nil` when it carries no
    /// information. A Teams window title reads "Subject | Organisation | account":
    /// the account (a " | " segment after the subject that starts with an
    /// address, such as "user@example.com (Guest)"), everything after it
    /// and the segment in front of it are cut, since they name the user and not
    /// the meeting. A personal account has no organisation, so there the
    /// segment before the address is the subject's last part and goes too:
    /// nothing in the title says which of the two forms it is. A title with
    /// " | " and no account, such as a channel meeting's "Channel | Meeting",
    /// is kept whole. A later segment whose first word holds an "@" ("R@D
    /// Team") counts as the account too, failing closed.
    /// Generic segments in front ("Meeting | Weekly Sync") are dropped, and a
    /// title that is only generic ("Join meeting", "New Recording 1"), starts
    /// with an empty segment, has no subject left, is nothing but an account
    /// ("user@example.com", "user@example.com (Guest)"; "Sync with
    /// user@example.com" is kept), or has no
    /// letter or digit, gives nil: a title the model cannot learn a spelling
    /// from only invites it to reuse it as the document title.
    ///
    /// Titles the app made up never get here (`PipelineJob.promptTitle`), so the
    /// generic list is not what keeps them out. It is best effort for real
    /// window titles that name no subject, and a title it misses only costs an
    /// uninformative `Title:` line.
    ///
    /// The result is one line of at most `maxPromptTitleLength` characters with
    /// no double quote of any kind, and the prompt puts it in quotes: for the
    /// OpenAI-compatible provider the built prompt is the system message, and a
    /// meeting subject is text whoever set up the meeting chose, so it must not
    /// be able to start a line of its own or close its quotes.
    static func promptTitle(from raw: String?) -> String? {
        guard let raw else { return nil }
        var segments = titleSegments(oneLine(raw))
        if let account = segments.indices.dropFirst().first(where: { isAccount(withoutLeadingJoinersAndMarks(segments[$0])) }) {
            segments.removeSubrange(account...)
            // Empty segments in front of the account do not stand in for the
            // organisation.
            while segments.count > 1, segments.last?.isEmpty == true {
                segments.removeLast()
            }
            // The organisation, unless it is all that is left.
            if segments.count > 1 { segments.removeLast() }
        }
        // An empty subject in front of " | " cannot be told from Teams'
        // " | Organisation | account" form, so it fails closed.
        guard segments.first?.isEmpty == false else { return nil }
        while let first = segments.first, isGeneric(first) {
            segments.removeFirst()
        }
        // The subject is only an account: it names a person, not the meeting.
        if let subject = segments.first, isAddressOnly(subject) { return nil }
        let joined = segments.filter { !$0.isEmpty }.joined(separator: " | ")
        let title = String(String.UnicodeScalarView(joined.unicodeScalars.map { doubleQuotes.contains($0) ? "'" : $0 }))
        // Checked on what is sent: the cap can cut off the only letters, land
        // on a separator, or leave only the address a longer subject started
        // with, whole or cut inside a role.
        var result = capped(title)
        if result.hasSuffix(" |") { result = String(result.dropLast(2)) }
        guard result.contains(where: { $0.isLetter || $0.isNumber }), !isAddressOnly(withoutOpenRole(result)) else {
            return nil
        }
        return result
    }

    /// The " | " segments of a title already on one line. It is cut into
    /// words at each space scalar, so a combining mark after a space does not
    /// glue two words together, and a word that is "|" once joiners and
    /// combining marks are taken out separates, wherever it is: adjacent
    /// separators ("Sub |  | account") leave an empty segment instead of
    /// gluing a "|" to the next one, while a "|" inside a word ("|Q3|
    /// Planning", "A|B Test") does not separate. A segment without a letter
    /// or digit counts as empty. Look-alike pipes (U+FF5C, U+2502, U+00A6)
    /// never separate; Teams writes an ASCII "|".
    private static func titleSegments(_ line: String) -> [String] {
        var segments: [[String]] = [[]]
        for word in line.unicodeScalars.split(separator: " ").map({ String(Substring($0)) }) {
            if withoutJoinersAndMarks(word) == "|" {
                segments.append([])
            } else {
                segments[segments.count - 1].append(word)
            }
        }
        return segments.map { words in
            let segment = words.joined(separator: " ")
            return segment.contains { $0.isLetter || $0.isNumber } ? segment : ""
        }
    }

    /// Zero-width joiner and non-joiner and combining marks (Mn, Me): what can
    /// sit next to a separator or an address without showing.
    private static func isJoinerOrMark(_ scalar: Unicode.Scalar) -> Bool {
        let category = scalar.properties.generalCategory
        return scalar == "\u{200C}" || scalar == "\u{200D}" || category == .nonspacingMark || category == .enclosingMark
    }

    private static func withoutJoinersAndMarks(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.filter { !isJoinerOrMark($0) }))
    }

    private static func withoutLeadingJoinersAndMarks(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.drop(while: isJoinerOrMark)))
    }

    /// `text` without a role the cap cut open at its end ("user@example.com (G").
    private static func withoutOpenRole(_ text: String) -> String {
        guard let open = text.lastIndex(where: { $0 == "(" || $0 == "[" }),
              !text[open...].contains(where: { $0 == ")" || $0 == "]" })
        else { return text }
        return String(text[..<open]).trimmingCharacters(in: .whitespaces)
    }

    /// `raw` on one line: whitespace and control characters (Cc) become a
    /// space, each run of them one space. Format characters (Cf: bidi controls,
    /// soft hyphen, byte order mark, tag characters) and default-ignorable code
    /// points (Hangul fillers, variation selectors) are deleted, except the
    /// zero-width non-joiner and joiner, which Persian and other scripts and
    /// emoji sequences need to read right. Other blank-looking characters
    /// (a braille blank, say) stay; a title of only those has no letter or
    /// digit, so `promptTitle(from:)` still gives none.
    private static func oneLine(_ raw: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in raw.unicodeScalars {
            let category = scalar.properties.generalCategory
            let invisible = category == .format || scalar.properties.isDefaultIgnorableCodePoint
            if invisible, scalar != "\u{200C}", scalar != "\u{200D}" { continue }
            scalars.append(category == .control || scalar.properties.isWhitespace ? " " : scalar)
        }
        return String(scalars).split(separator: " ").joined(separator: " ")
    }

    /// At most `maxPromptTitleLength` characters and `maxPromptTitleScalars`
    /// scalars, cut between characters.
    private static func capped(_ title: String) -> String {
        var result = ""
        var scalarCount = 0
        for character in title.prefix(maxPromptTitleLength) {
            scalarCount += character.unicodeScalars.count
            guard scalarCount <= maxPromptTitleScalars else { break }
            result.append(character)
        }
        return result.trimmingCharacters(in: .whitespaces)
    }

    private static func isGeneric(_ segment: String) -> Bool {
        matches(genericTitleExpression, segment)
    }

    /// A segment that starts with an address ("user@example.com", or
    /// "user@example.com (Guest)" for a guest, whatever follows), the account
    /// a Teams window title ends with. A typed "Standup @ office" is none.
    private static func isAccount(_ segment: String) -> Bool {
        matches(accountExpression, segment)
    }

    /// The longest title the prompt gets, in characters. A meeting subject is
    /// a line, not a paragraph.
    static let maxPromptTitleLength = 120

    /// The most Unicode scalars the prompt title may hold. A character can be
    /// made of any number of combining marks, so the character cap alone does
    /// not bound the text.
    static let maxPromptTitleScalars = 480

    /// `"` and the typographic double quotes that read as one, so a title
    /// cannot seem to close the quotes it is put in.
    private static let doubleQuotes: Set<Unicode.Scalar> = [
        "\"", "\u{201C}", "\u{201D}", "\u{201E}", "\u{201F}", "\u{2033}", "\u{FF02}",
    ]

    private static func matches(_ expression: NSRegularExpression?, _ text: String) -> Bool {
        expression?.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    /// Nothing but an account: an address, with or without roles in
    /// parentheses or brackets after it ("user@example.com (Guest)").
    private static func isAddressOnly(_ text: String) -> Bool {
        matches(addressOnlyExpression, text)
    }

    // An address is "local@host"; the host needs no dot ("user@corp"), so a
    // form the account check does not expect still counts as one.
    private static let addressOnlyExpression = try? NSRegularExpression(
        pattern: #"^[^\s@]+@[^\s@]+(\s*(\([^()]*\)|\[[^\[\]]*\]))*$"#,
    )

    private static let accountExpression = try? NSRegularExpression(pattern: #"^[^\s@]+@[^\s@]+(\s.*)?$"#)

    private static let genericTitleExpression = try? NSRegularExpression(
        pattern: genericTitlePattern, options: .caseInsensitive,
    )

    /// The zoom entries are Zoom's stock call-window titles, the same ones
    /// `AppMeetingPattern.zoom` matches in `MeetingPatterns.swift`.
    private static let genericTitlePattern =
        #"^(rejoindre la réunion|réunion microsoft teams|join meeting|réunion|meeting|call|appel|new recording( \d+)?|"#
            + #"whatsapp( call)?|facetime|\d+ min meeting|zoom meeting|zoom webinar)$"#

    private static func meetingTimeContext(metadata: MeetingPromptMetadata?, title: String?) -> String {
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
    static func saveTranscript(_ text: String, basename: String, dir: URL) throws -> URL {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("\(basename).txt")
        try text.write(to: url, atomically: true, encoding: .utf8)
        // Transcripts contain verbatim meeting speech — restrict to owner-only.
        try FileManager.default.restrictToOwner(url)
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
    static func saveProtocol(_ markdown: String, basename: String, dir: URL) throws -> URL {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("\(basename).md")
        try markdown.write(to: url, atomically: true, encoding: .utf8)
        // Protocol markdown summarises the meeting — restrict to owner-only.
        try FileManager.default.restrictToOwner(url)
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
    static func basename(title: String, startTime: Date, shortID: String) -> String {
        let date = filenameFormatter.string(from: startTime)
        let slug = sanitizeSlug(title)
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
    static func extractTitle(from markdown: String) -> String? {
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

    /// Longest slug `toSnakeCase` returns, in UTF-8 bytes. A file name component
    /// holds at most 255 bytes on APFS; the longest artifact suffix
    /// (`_app_16k.wav`, `_naming.json`) and a `_<shortID>` collision guard still
    /// have to fit after the slug.
    static let maxSlugBytes = 100

    /// Convert arbitrary text (e.g. an AI meeting title) to a path-safe
    /// snake_case slug: lowercase alphanumerics, every other run of characters
    /// collapsed to one underscore, no leading or trailing underscore, cut to
    /// `maxSlugBytes` on a character boundary. Returns `nil` if nothing
    /// alphanumeric remains, so the caller can keep the timestamped name rather
    /// than file every such meeting under one generic word.
    static func toSnakeCase(_ text: String) -> String? {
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

        var capped = ""
        for character in result {
            guard capped.utf8.count + character.utf8.count <= maxSlugBytes else { break }
            capped.append(character)
        }
        while capped.hasSuffix("_") {
            capped.removeLast()
        }
        return capped.isEmpty ? nil : capped
    }
}

enum ProtocolError: LocalizedError {
    #if !APPSTORE
        case cliNotFound(String)
        case cliFailed(Int, String)
        case timeout
    #endif
    case emptyProtocol
    case httpError(Int, String)
    case connectionFailed(String)
    case generationTimedOut(Int)
    case protocolTruncated

    var errorDescription: String? {
        switch self {
        #if !APPSTORE
            case let .cliNotFound(bin): "'\(bin)' CLI not found. Install: npm install -g @anthropic-ai/claude-code"

            case let .cliFailed(code, stderr): "Claude CLI exited with code \(code)\(stderr.isEmpty ? "" : ": \(stderr)")"

            case .timeout: "Claude CLI took too long (>10 min)"
        #endif

        case .emptyProtocol: "Meeting notes are empty: the provider returned no text."

        case let .httpError(code, body): "HTTP \(code)\(body.isEmpty ? "" : ": \(body)")"

        case let .connectionFailed(reason): "Connection failed: \(reason)"

        case let .generationTimedOut(seconds): "Meeting notes generation timed out after \(seconds)s. The LLM endpoint is stuck or too slow — try a smaller model or shorter context."

        case .protocolTruncated: "Meeting notes were cut off before finishing (model hit its output/context limit). Raise the limit or shorten the transcript."
        }
    }
}
