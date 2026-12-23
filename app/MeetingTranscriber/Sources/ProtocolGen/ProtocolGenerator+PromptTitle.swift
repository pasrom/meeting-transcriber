// The meeting title as the protocol prompt receives it: one line, capped,
// without the organisation and account of a Teams window title, and nil when
// nothing in it names the meeting. `titleWithoutAccount` is the same cut of the
// account alone, for a title that leaves the app. Split out of `ProtocolGenerator.swift` to
// keep that file under the line cap.
import Foundation

extension ProtocolGenerator {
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
        let all = titleSegments(raw)
        var segments = (segmentsBeforeAccount(all) ?? all).map(\.text)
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

    /// The title as the user knows it, without the organisation and account a
    /// Teams window title ends with, for a reader outside the app. Everything
    /// else stays as it is, line breaks and quotes included: unlike the prompt,
    /// that reader needs no short line of plain text, so none of the other
    /// cleaning of `promptTitle(from:)` applies. Nil when the title is blank or
    /// names nothing but an account.
    package static func titleWithoutAccount(_ raw: String) -> String? {
        var title = raw
        if let kept = segmentsBeforeAccount(titleSegments(raw)) {
            // Fails closed on an empty subject, as `promptTitle(from:)` does.
            guard kept.first?.text.isEmpty == false, let last = kept.last(where: { !$0.text.isEmpty }) else { return nil }
            title = String(raw.unicodeScalars[..<last.end])
        }
        guard title.contains(where: { !$0.isWhitespace }) else { return nil }
        let named = titleSegments(title).map(\.text).filter { !$0.isEmpty }
        return isAddressOnly(withoutLeadingJoinersAndMarks(named.joined(separator: " | "))) ? nil : title
    }

    /// What is left of a Teams window title, "Subject | Organisation | account",
    /// once the account and the segment in front of it are cut; nil when no
    /// segment after the subject is an account. At least one segment is left,
    /// and it can be empty.
    private static func segmentsBeforeAccount(_ segments: [TitleSegment]) -> [TitleSegment]? { // swiftlint:disable:this discouraged_optional_collection
        let texts = segments.map { withoutLeadingJoinersAndMarks($0.text) }
        guard let account = texts.indices.dropFirst().first(where: { isAccount(texts[$0]) }) else { return nil }
        var kept = Array(segments[..<account])
        // Empty segments in front of the account do not stand in for the
        // organisation.
        while kept.count > 1, kept.last?.text.isEmpty == true {
            kept.removeLast()
        }
        // The organisation, unless it is all that is left.
        if kept.count > 1 { kept.removeLast() }
        return kept
    }

    /// One " | " segment of a title: its words on one line, and where the last
    /// of them ends in the title it was read from.
    private struct TitleSegment {
        var text: String
        var end: String.Index
    }

    /// The " | " segments of a title. It is cut into words at each whitespace
    /// or control scalar, so a combining mark after a space does not
    /// glue two words together, and a word that is "|" once joiners and
    /// combining marks are taken out separates, wherever it is: adjacent
    /// separators ("Sub |  | account") leave an empty segment instead of
    /// gluing a "|" to the next one, while a "|" inside a word ("|Q3|
    /// Planning", "A|B Test") does not separate. A segment without a letter
    /// or digit counts as empty. Look-alike pipes (U+FF5C, U+2502, U+00A6)
    /// never separate; Teams writes an ASCII "|".
    private static func titleSegments(_ raw: String) -> [TitleSegment] {
        var segments: [(words: [String], end: String.Index)] = [([], raw.startIndex)]
        for piece in raw.unicodeScalars.split(whereSeparator: { visible($0) == " " }) {
            let word = String(String.UnicodeScalarView(piece.compactMap(visible)))
            if word.isEmpty { continue }
            if withoutJoinersAndMarks(word) == "|" {
                segments.append(([], piece.endIndex))
            } else {
                segments[segments.count - 1].words.append(word)
                segments[segments.count - 1].end = piece.endIndex
            }
        }
        return segments.map { segment in
            let text = segment.words.joined(separator: " ")
            return TitleSegment(text: text.contains { $0.isLetter || $0.isNumber } ? text : "", end: segment.end)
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

    /// `scalar` as a title on one line shows it: a space for whitespace and
    /// control characters (Cc), nil for format characters (Cf: bidi controls,
    /// soft hyphen, byte order mark, tag characters) and default-ignorable code
    /// points (Hangul fillers, variation selectors), except the
    /// zero-width non-joiner and joiner, which Persian and other scripts and
    /// emoji sequences need to read right. Other blank-looking characters
    /// (a braille blank, say) stay; a title of only those has no letter or
    /// digit, so `promptTitle(from:)` still gives none.
    private static func visible(_ scalar: Unicode.Scalar) -> Unicode.Scalar? {
        if scalar == "\u{200C}" || scalar == "\u{200D}" { return scalar }
        let category = scalar.properties.generalCategory
        if category == .format || scalar.properties.isDefaultIgnorableCodePoint { return nil }
        return category == .control || scalar.properties.isWhitespace ? " " : scalar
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
}
