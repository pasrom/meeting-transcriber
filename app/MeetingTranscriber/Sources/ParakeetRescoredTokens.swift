import FluidAudio
import Foundation

/// Carries CTC vocabulary replacements back into the token timings that
/// `ParakeetTokenGrouping` turns into segments.
///
/// `VocabularyRescorer` rewrites the transcript text but leaves the token
/// timings untouched, and the segments are built from the timings, so without
/// this step every replacement would be lost from the transcript.
enum ParakeetRescoredTokens {
    /// One applied replacement: `term` replaces the tokens in `tokenRange`, a
    /// half-open index range into the token timings passed to rescoring.
    struct Replacement: Equatable {
        let tokenRange: Range<Int>
        let term: String
    }

    /// The outcome of one vocabulary rescoring pass that changed the text.
    struct Pass {
        let text: String
        let detectedTerms: [String]
        let appliedTerms: [String]
        let replacements: [Replacement]

        init(text: String, detectedTerms: [String], appliedTerms: [String], replacements: [Replacement]) {
            self.text = text
            self.detectedTerms = detectedTerms
            self.appliedTerms = appliedTerms
            self.replacements = replacements
        }

        init(_ output: VocabularyRescorer.RescoreOutput) {
            let applied = output.replacements.filter(\.shouldReplace)
            self.init(
                text: output.text,
                detectedTerms: output.replacements.compactMap(\.replacementWord),
                appliedTerms: applied.compactMap(\.replacementWord),
                // A replacement whose tokens are not contiguous has no range;
                // its tokens keep the decoded text.
                replacements: applied.compactMap { result in
                    guard let term = result.replacementWord, let range = result.tokenRange else { return nil }
                    return Replacement(tokenRange: range, term: term)
                },
            )
        }
    }

    /// Replace each replacement's tokens with one token that spans their time
    /// range and reads as the term. The whitespace before the first token and
    /// the punctuation around the replaced words are kept, so word and
    /// sentence boundaries, and with them the segment timestamps, stay put.
    /// A range that is empty, out of bounds or overlaps an earlier one is skipped.
    static func applying(_ replacements: [Replacement], to timings: [TokenTiming]) -> [TokenTiming] {
        var patched = timings
        // From the last range back, so earlier indices stay valid.
        var appliedLowerBound = timings.count
        for replacement in replacements.sorted(by: { $0.tokenRange.lowerBound > $1.tokenRange.lowerBound }) {
            let range = replacement.tokenRange
            guard !range.isEmpty, range.lowerBound >= 0, range.upperBound <= appliedLowerBound else { continue }
            let span = timings[range]
            // swiftlint:disable:next force_unwrapping
            let first = span.first!, last = span.last!
            let merged = TokenTiming(
                token: renderedToken(term: replacement.term, replacing: span.map(\.token).joined()),
                tokenId: first.tokenId,
                startTime: first.startTime,
                endTime: last.endTime,
                confidence: span.map(\.confidence).min() ?? first.confidence,
            )
            patched.replaceSubrange(range, with: [merged])
            appliedLowerBound = range.lowerBound
        }
        return patched
    }

    /// `term` with the leading word separator of `original` and the punctuation
    /// that opens and closes it: " (Zantrivox)," → " (Zentrivox),".
    static func renderedToken(term: String, replacing original: String) -> String {
        let separator = String(original.prefix(while: isWordSeparator))
        let word = original.drop(while: isWordSeparator).trimmingCharacters(in: .whitespacesAndNewlines)
        let closing = String(word.reversed().prefix(while: closingPunctuation.contains).reversed())
        let opening = String(word.prefix(while: openingPunctuation.contains))
        // A span of punctuation alone has no boundary to keep.
        guard !term.isEmpty, closing.count < word.count, opening.count < word.count else { return separator + term }

        // The term may already end or start with part of the run ("Inc." before ".").
        let closingKept = (0 ... closing.count).reversed().first { term.hasSuffix(closing.prefix($0)) } ?? 0
        let openingKept = (0 ... opening.count).reversed().first { term.hasPrefix(opening.suffix($0)) } ?? 0
        return separator + opening.dropLast(openingKept) + term + closing.dropFirst(closingKept)
    }

    private static func isWordSeparator(_ character: Character) -> Bool {
        character == "▁" || character.isWhitespace
    }

    // The same sets FluidAudio's rescorer keeps around a replaced span.
    private static let closingPunctuation: Set<Character> = [
        ".", ",", "!", "?", ";", ":", "…", ")", "]", "}", "\"", "”", "»",
    ]
    private static let openingPunctuation: Set<Character> = ["(", "[", "{", "\"", "“", "«", "¿", "¡"]
}
