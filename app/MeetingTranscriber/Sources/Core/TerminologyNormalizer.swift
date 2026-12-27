import Foundation

/// Opt-in canonical spelling rules applied after ASR. Each non-empty line uses
/// `Canonical => spoken variant | another variant`. Matching is deliberately
/// whole-word/phrase and case-insensitive. Rules are bounded before compiling
/// regular expressions because this runs on the main-actor pipeline path.
package struct TerminologyNormalizer: Sendable {
    static let maximumRulesTextBytes = 64 * 1024
    static let maximumRuleCount = 200
    static let maximumTermBytes = 512

    package struct Diagnostics: Equatable, Sendable {
        let activeRuleCount: Int
        let ignoredLineCount: Int
        let isTooLarge: Bool

        var message: String {
            if isTooLarge {
                return "Spelling rules are too large to apply."
            }
            var result = "\(activeRuleCount) active spelling rule\(activeRuleCount == 1 ? "" : "s")."
            if ignoredLineCount > 0 {
                result += " \(ignoredLineCount) invalid line\(ignoredLineCount == 1 ? " was" : "s were") ignored."
            }
            return result
        }
    }

    private let rules: [Rule]
    let diagnostics: Diagnostics

    package var isEmpty: Bool {
        rules.isEmpty
    }

    package init(rulesText: String = "") {
        let result = Self.parse(rulesText)
        rules = result.rules
        diagnostics = result.diagnostics
    }

    package func normalize(_ text: String) -> String {
        normalize(joining: [text])[0].text
    }

    /// One of the texts given to `normalize(joining:)`, after the rules.
    package struct Part {
        package let text: String
        /// Whether the start of this text went to the one before it. For a
        /// text left empty: its words are there, not in the one after it.
        package let gaveWordsBack: Bool
    }

    /// The rules applied to texts that follow each other, so that a phrase cut
    /// between two of them is found too. One pass over the joined text, not a
    /// second pass over the cuts: rules must not apply to each other's result.
    ///
    /// Returns one part per text. A replacement with as many words as it
    /// replaces is cut at the same word. Any other goes whole to the text that
    /// held more of the phrase, together with what is attached to it, such as a
    /// comma; every other word stays in its text. A text that held nothing else
    /// comes back empty.
    package func normalize(joining texts: [String]) -> [Part] {
        let joined = texts.joined(separator: " ")
        // UTF-16 throughout, the unit the matches come in.
        let source = Array(joined.utf16)
        var cutLocations: [Int] = []
        for text in texts.dropLast() {
            cutLocations.append((cutLocations.last.map { $0 + 1 } ?? 0) + text.utf16.count)
        }

        var output: [UInt16] = []
        var cuts: [Cut] = []
        var copied = 0
        for replacement in replacements(in: joined) {
            while cuts.count < cutLocations.count, cutLocations[cuts.count] < replacement.range.location {
                cuts.append(.at(output.count + cutLocations[cuts.count] - copied))
            }
            output += source[copied ..< replacement.range.location]
            while cuts.count < cutLocations.count, cutLocations[cuts.count] < replacement.range.upperBound {
                cuts.append(Self.cut(replacement, at: cutLocations[cuts.count], in: source, outputLocation: output.count))
            }
            output += replacement.canonical.utf16
            copied = replacement.range.upperBound
        }
        while cuts.count < cutLocations.count {
            cuts.append(.at(output.count + cutLocations[cuts.count] - copied))
        }
        output += source[copied...]
        return Self.parts(of: output, cuts: cuts)
    }

    /// Where a cut between two texts falls in the normalized text.
    private enum Cut {
        /// At the whitespace there.
        case at(Int)
        /// At the first whitespace from there on; the words before it go back.
        case after(Int)
        /// At the last whitespace before there.
        case before(Int)
    }

    /// Where a cut inside `replacement` goes, its canonical form being written
    /// at `outputLocation`.
    private static func cut(
        _ replacement: Replacement, at location: Int, in source: [UInt16], outputLocation: Int,
    ) -> Cut {
        let range = replacement.range
        let before = source[range.location ..< location], after = source[(location + 1) ..< range.upperBound]
        let canonical = Array(replacement.canonical.utf16)
        let canonicalWords = canonical.split(whereSeparator: isSpace)
        let wordsBefore = before.split(whereSeparator: isSpace).count
        if wordsBefore > 0, wordsBefore + after.split(whereSeparator: isSpace).count == canonicalWords.count {
            return .at(outputLocation + canonicalWords[wordsBefore - 1].endIndex)
        }
        return before.count >= after.count ? .after(outputLocation + canonical.count) : .before(outputLocation)
    }

    private static func parts(of text: [UInt16], cuts: [Cut]) -> [Part] {
        var parts: [Part] = []
        var start = 0
        var gaveWordsBack = false
        for cut in cuts {
            let end: Int
            let next: Int
            switch cut {
            case let .at(space):
                (end, next) = (space, space + 1)

            case let .after(location):
                end = text[location...].firstIndex(where: isSpace) ?? text.count
                next = min(end + 1, text.count)

            case let .before(location):
                let space = text[..<location].lastIndex(where: isSpace)
                (end, next) = (space ?? 0, space.map { $0 + 1 } ?? 0)
            }
            // Two cuts can land on one whitespace; the text between them is then empty.
            let part = text[start ..< max(start, end)]
            parts.append(Part(text: String(decoding: part, as: UTF16.self), gaveWordsBack: gaveWordsBack))
            start = max(start, next)
            gaveWordsBack = if case .after = cut { true } else { false }
        }
        parts.append(Part(text: String(decoding: text[start...], as: UTF16.self), gaveWordsBack: gaveWordsBack))
        return parts
    }

    private static func isSpace(_ unit: UInt16) -> Bool {
        Unicode.Scalar(unit)?.properties.isWhitespace ?? false
    }

    /// What to replace in `text`, in order and without overlaps: the earliest
    /// match first, at one place the longest, then the first rule.
    private func replacements(in text: String) -> [Replacement] {
        var candidates: [Replacement] = []
        let sourceRange = NSRange(text.startIndex..., in: text)
        for (ruleIndex, rule) in rules.enumerated() {
            rule.expression.enumerateMatches(in: text, range: sourceRange) { match, _, _ in
                guard let match else { return }
                candidates.append(
                    Replacement(range: match.range, canonical: rule.canonical, ruleIndex: ruleIndex),
                )
            }
        }

        let sorted = candidates.sorted { lhs, rhs in
            (lhs.range.location, -lhs.range.length, lhs.ruleIndex)
                < (rhs.range.location, -rhs.range.length, rhs.ruleIndex)
        }
        var selected: [Replacement] = []
        var nextAvailableLocation = 0
        for candidate in sorted where candidate.range.location >= nextAvailableLocation {
            selected.append(candidate)
            nextAvailableLocation = candidate.range.upperBound
        }
        return selected
    }

    private struct Rule: @unchecked Sendable {
        let canonical: String
        let expression: NSRegularExpression
    }

    private struct Replacement {
        let range: NSRange
        let canonical: String
        let ruleIndex: Int
    }

    private struct ParseResult {
        let rules: [Rule]
        let diagnostics: Diagnostics
    }

    private static func orderedAlternatives(canonical: String, variants: [String]) -> [String] {
        ([canonical] + variants)
            .enumerated()
            .sorted { lhs, rhs in
                if lhs.element.count != rhs.element.count {
                    return lhs.element.count > rhs.element.count
                }
                return lhs.offset < rhs.offset
            }
            .map(\.element)
    }

    private static func parse(_ text: String) -> ParseResult {
        guard text.utf8.count <= maximumRulesTextBytes else {
            return ParseResult(
                rules: [],
                diagnostics: Diagnostics(activeRuleCount: 0, ignoredLineCount: 0, isTooLarge: true),
            )
        }

        var ignoredLineCount = 0
        var rules: [Rule] = []
        for line in text.components(separatedBy: .newlines) {
            guard !line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            guard rules.count < maximumRuleCount else {
                ignoredLineCount += 1
                continue
            }
            let pieces = line.components(separatedBy: "=>")
            guard pieces.count == 2 else {
                ignoredLineCount += 1
                continue
            }
            let canonical = pieces[0].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !canonical.isEmpty, canonical.utf8.count <= maximumTermBytes else {
                ignoredLineCount += 1
                continue
            }

            var seen = Set<String>()
            let variants = pieces[1]
                .components(separatedBy: "|")
                .map { variant in variant.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { variant in
                    !variant.isEmpty
                        && variant.utf8.count <= maximumTermBytes
                        && seen.insert(variant.folding(
                            options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"),
                        )).inserted
                }
            guard !variants.isEmpty else {
                ignoredLineCount += 1
                continue
            }

            // Regex alternation is leftmost-first. Try the longest complete
            // phrase first so both directions work when one term prefixes the
            // other: `Kubernetes => Kubernetes Cluster` contracts the latter,
            // while `Kubernetes Cluster => Cluster` still expands the latter.
            // Keep the configured order for equal-length terms so the pattern
            // is deterministic; the replacement is always the canonical form.
            let alternatives = orderedAlternatives(canonical: canonical, variants: variants)
                .map(NSRegularExpression.escapedPattern(for:))
                .joined(separator: "|")
            let pattern = "(?<![\\p{L}\\p{N}])(?:\(alternatives))(?![\\p{L}\\p{N}])"
            guard let expression = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
                ignoredLineCount += 1
                continue
            }
            rules.append(Rule(canonical: canonical, expression: expression))
        }
        return ParseResult(
            rules: rules,
            diagnostics: Diagnostics(
                activeRuleCount: rules.count,
                ignoredLineCount: ignoredLineCount,
                isTooLarge: false,
            ),
        )
    }
}
