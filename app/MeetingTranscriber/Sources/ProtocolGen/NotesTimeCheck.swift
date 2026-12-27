import Foundation

package extension ProtocolInstructions {
    /// `notes` without the times the model made up (`NotesTimeCheck`), when the
    /// template asks for them in the words of the built-in one: that one itself,
    /// or a copy of it. Nil for any other template, also one with a `[MM:SS]` of
    /// its own: its notes stay as the model wrote them, since nobody but the
    /// user knows what the times in them are.
    func checkingTimes(in notes: String, transcript: String, meetingStartTime: Date?) -> NotesTimeCheck.Result? {
        guard template.contains(ProtocolGenerator.timesRule) else { return nil }
        let meetingTime = meetingStartTime.map { ProtocolGenerator.meetingMetadata(for: $0).time }
        return NotesTimeCheck(transcript: transcript, meetingTime: meetingTime).apply(to: notes)
    }
}

/// Checks the times a model put behind decisions and tasks against the
/// transcript. A model, a small one above all, writes times that no line has,
/// and a reference that leads nowhere is worse than none.
///
/// A reference is a time in square brackets, the form the template asks for.
/// One that a transcript line starts with stays, spelled as the line has it, so
/// that a search finds it. Any other goes, with the space, comma or lead-in
/// word that belonged to it, unless it is a clock time somebody said as such or
/// the meeting's own: that one only loses the brackets. Every other time in the
/// notes may be content, a clock time said in words ("half past two" becomes
/// "(14:30)"), a range or a ratio, and is never touched, in parentheses either.
///
/// It cannot tell whether a time that exists is the right one.
package struct NotesTimeCheck {
    package struct Result: Equatable {
        package let notes: String
        package let kept: Int
        package let removed: Int
    }

    /// One bracket in the notes and what becomes of it: nil when it goes.
    private struct Reference {
        let range: Range<Substring.Index>
        let text: String?
        let isStamp: Bool
    }

    /// Seconds into the recording, and the time as the transcript writes it.
    private let stamps: [Int: String]
    /// Clock times that were said, in minutes since midnight.
    private let clockTimes: Set<Int>

    /// `meetingTime` is the start as the prompt gives it, `HH:mm`.
    init(transcript: String, meetingTime: String?) {
        var stamps: [Int: String] = [:]
        var spoken = meetingTime ?? ""
        for line in transcript.split(whereSeparator: \.isNewline) {
            var text = line
            if let stamp = line.prefixMatch(of: Self.lineStamp) {
                stamps[Self.seconds(stamp.1)] = String(stamp.1)
                text = line[stamp.range.upperBound...]
            }
            spoken += "\n" + text
        }
        self.stamps = stamps
        clockTimes = Self.clockTimes(in: spoken)
    }

    func apply(to notes: String) -> Result {
        let references = notes[...].matches(of: Self.bracket).compactMap { match in
            reference(match.output.1, range: match.range)
        }
        var result = ""
        var rest = notes[...]
        for group in Self.grouped(references, in: notes) {
            guard let first = group.first, let last = group.last else { continue }
            result += rest[..<first.range.lowerBound]
            let texts = group.compactMap(\.text)
            if texts.isEmpty {
                rest = notes[last.range.upperBound...]
                Self.closeGap(before: &result, after: &rest)
                continue
            }
            if texts.count == group.count {
                // Nothing goes, so what stands between them stays too.
                for (reference, next) in zip(group, group.dropFirst()) {
                    result += (reference.text ?? "") + notes[reference.range.upperBound ..< next.range.lowerBound]
                }
                result += last.text ?? ""
            } else {
                result += texts.joined(separator: ", ")
            }
            rest = notes[last.range.upperBound...]
        }
        return Result(
            notes: result + rest,
            kept: references.count { $0.isStamp }, removed: references.count { $0.text == nil },
        )
    }

    /// Nil for a bracket that holds anything but times.
    private func reference(_ inner: Substring, range: Range<Substring.Index>) -> Reference? {
        guard inner.wholeMatch(of: Self.timesOnly) != nil else { return nil }
        let times = inner.matches(of: Self.time).map(\.output)
        let known = times.compactMap { stamps[Self.seconds($0)] }
        guard !known.isEmpty else {
            let wasSaid = !times.isEmpty && times.allSatisfy { $0.count <= 5 && clockTimes.contains(Self.seconds($0)) }
            return Reference(range: range, text: wasSaid ? String(inner) : nil, isStamp: false)
        }
        // A range or list keeps its form only when all of it is known.
        var spelled = known.makeIterator()
        let text = known.count == times.count
            ? inner.replacing(Self.time) { spelled.next() ?? String($0.output) } : Substring(known.joined(separator: ", "))
        return Reference(range: range, text: "[\(text)]", isStamp: true)
    }

    /// References with nothing but a comma, a dash or an "and" between them.
    private static func grouped(_ references: [Reference], in notes: String) -> [[Reference]] {
        references.reduce(into: []) { groups, reference in
            if let previous = groups.last?.last,
               notes[previous.range.upperBound ..< reference.range.lowerBound].wholeMatch(of: joiner) != nil {
                groups[groups.count - 1].append(reference)
            } else {
                groups.append([reference])
            }
        }
    }

    // MARK: - The text around a reference that goes

    /// Leaves the text as if the reference had never been written. `after` is
    /// only ever sliced: the next reference is found in it by its index.
    private static func closeGap(before: inout String, after: inout Substring) {
        // Only the line it stands in can change.
        let lineStart = before.lastIndex(where: \.isNewline).map { before.index(after: $0) } ?? before.startIndex
        var line = String(before[lineStart...])
        before.removeSubrange(lineStart...)
        defer { before += line }

        // What held only the reference goes with it: "**[12:34]**", "(see [12:34])".
        while true {
            line.replace(leadIn) { $0.output.1 }
            guard let pair = enclosing.first(where: { line.hasSuffix($0.0) && after.hasPrefix($0.1) }) else { break }
            line.removeLast(pair.0.count)
            after = after.dropFirst(pair.1.count)
        }
        if line.wholeMatch(of: blockStart) != nil {
            // "- [12:34]: Text" becomes "- Text".
            if let gap = after.prefixMatch(of: #/[ \t]*(?:[:–—-][ \t]+)?/#) { after = after[gap.range.upperBound...] }
            // A list item that was nothing but the time goes as a whole.
            if line.wholeMatch(of: listMarker) != nil, after.first?.isNewline ?? true {
                line = ""
                after = after.dropFirst()
            }
            return
        }
        let withSpace = line
        line.replace(#/[ \t]+$/#, with: "")
        let hadSpace = line != withSpace
        // What led to it: "Text, [12:34]." and "Text - [12:34]".
        if after.prefixMatch(of: #/[ \t]*(?:[.,;)|]|\n|\r|$)/#) != nil {
            line.replace(#/(?:[ \t]*[,;]|[ \t]+[–—-])$/#, with: "")
        }
        if hadSpace, let next = after.first, next.isLetter || next.isNumber || "|([".contains(next) { line += " " }
    }

    private static let enclosing = [("(", ")"), ("**", "**"), ("__", "__"), ("*", "*"), ("_", "_"), ("`", "`")]

    /// A word that only leads to the time. English and German: in another
    /// language it is left standing.
    nonisolated(unsafe) private static let leadIn: Regex<(Substring, Substring)> =
        #/(^|[\s(])(?:[Aa]t|[Ss]ee|[Aa]round|[Uu]m|[Bb]ei|[Ss]iehe|[Aa]b|[Gg]egen|ca\.)[ \t]*$/#

    /// Up to the first word of a line, list item, quote, heading or table cell.
    nonisolated(unsafe) private static let blockStart: Regex<Substring> =
        #/[ \t]*(?:(?:[-*+>]|\#{1,6}|\d{1,3}[.)])[ \t]+)*|.*\|[ \t]*/#

    nonisolated(unsafe) private static let listMarker: Regex<Substring> =
        #/[ \t]*(?:[-*+]|\d{1,3}[.)])[ \t]+/#

    // MARK: - Reading times

    // Each pattern is built once: building one takes a millisecond, and they
    // run for every line and reference. A `Regex` is not `Sendable`; these are
    // literals without a transform, only ever read.

    nonisolated(unsafe) private static let lineStamp: Regex<(Substring, Substring)> =
        #/\s*\[(\d{1,3}:\d{2}(?::\d{2})?)\]/#

    /// In square brackets, with the target when the model made a link of it: an
    /// anchor, a path, an address or nothing. Other parentheses are text, and so
    /// is `(#1234)`, which can be a ticket.
    nonisolated(unsafe) private static let bracket: Regex<(Substring, Substring)> =
        #/\[([^\[\]()\n]+)\](?:\((?:(?:#(?!\d+\))|\.{0,2}/|[A-Za-z][A-Za-z0-9+.\-]*://)[^()\s]*)?\))?/#

    /// Times and what joins them, or the `MM:SS` of the template, which a
    /// model can leave standing.
    nonisolated(unsafe) private static let timesOnly: Regex<Substring> =
        #/[ \t]*(?:(?:[\d:]*\d:\d{2}|(?:HH?:)?MM:SS)(?:[ \t]*(?:[,;\/&–—-]|and|und|to|bis)[ \t]*|[ \t]*$))+/#

    nonisolated(unsafe) private static let time: Regex<Substring> =
        #/\d{1,3}:\d{2}(?::\d{2})?/#

    nonisolated(unsafe) private static let joiner: Regex<Substring> =
        #/[ \t]*(?:[,;\/&–—-]|and|und|to|bis)?[ \t]*/#

    /// `12:34` as 754. For a clock time the same sum counts minutes.
    private static func seconds(_ time: Substring) -> Int {
        time.split(separator: ":").reduce(0) { $0 * 60 + (Int($1) ?? 0) }
    }

    /// As speech recognition writes them: `14:30`, `14.30 Uhr`, `14 Uhr 30`,
    /// `2:30 p.m.`. The last counts on both clocks.
    private static func clockTimes(in text: String) -> Set<Int> {
        var times: Set<Int> = []
        for match in text.matches(of: #/\b(\d{1,2}):([0-5]\d)\b/#) {
            times.insert(seconds(match.output.1 + ":" + match.output.2))
        }
        for match in text.matches(of: #/\b(\d{1,2})(?:[.:](\d{2}))? ?Uhr(?: (\d{2})\b)?/#) {
            times.insert(seconds(match.output.1 + ":" + (match.output.2 ?? match.output.3 ?? "00")))
        }
        for match in text.matches(of: #/\b(\d{1,2})(?::(\d{2}))? ?([AaPp])\.?[Mm]\b/#) {
            let time = seconds(match.output.1 + ":" + (match.output.2 ?? "00"))
            times.formUnion(match.output.3.lowercased() == "p" ? [time, time + 720] : [time])
        }
        return times.filter { $0 < 24 * 60 }
    }
}
