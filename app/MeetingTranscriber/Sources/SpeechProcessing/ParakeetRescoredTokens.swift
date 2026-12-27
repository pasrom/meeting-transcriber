import FluidAudio
import Foundation

/// Carries CTC vocabulary replacements back into the token timings that
/// `ParakeetTokenGrouping` turns into segments.
///
/// `VocabularyRescorer` rewrites the transcript text but leaves the token
/// timings untouched, and the segments are built from the timings, so without
/// this step every replacement would be lost from the transcript.
enum ParakeetRescoredTokens {
    /// What `VocabularyRescorer` returns, less `RescoreOutput` itself: that has
    /// no public initialiser, while a test can decode a `RescoringResult`.
    typealias RescorerOutput = (text: String, results: [VocabularyRescorer.RescoringResult])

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

        init(_ output: RescorerOutput) {
            let applied = output.results.filter(\.shouldReplace)
            text = output.text
            detectedTerms = output.results.compactMap(\.replacementWord)
            appliedTerms = applied.compactMap(\.replacementWord)
            // A replacement whose tokens are not contiguous has no range;
            // its tokens keep the decoded text.
            replacements = applied.compactMap { result in
                guard let term = result.replacementWord, let range = result.tokenRange else { return nil }
                return Replacement(tokenRange: range, term: term)
            }
        }

        /// Counts what reaches the segments, not what the rescorer applied to
        /// the text. No terms, so the log can carry it in the clear.
        var logSummary: String {
            let skipped = appliedTerms.count - replacements.count
            return "applied \(replacements.count) replacement(s), \(skipped) without a token range left as decoded"
        }

        /// `result` with the rescored text. The rescorer rewrites the text only.
        /// The segments are built from the token timings, so the replaced words
        /// are written into them too.
        func rewriting(_ result: ASRResult, timings: [TokenTiming]) -> ASRResult {
            ASRResult(
                text: text,
                confidence: result.confidence,
                duration: result.duration,
                processingTime: result.processingTime,
                tokenTimings: applying(replacements, to: timings),
                ctcDetectedTerms: detectedTerms.isEmpty ? nil : detectedTerms,
                ctcAppliedTerms: appliedTerms.isEmpty ? nil : appliedTerms,
            )
        }
    }

    /// `timings` with each whitespace-only token written into the token after it,
    /// which keeps its own times, and without empty tokens. The rescorer finds the same words either way,
    /// but it counts such a token to neither word around it, and a replacement
    /// of both ("Office 365", decoded as " Office", " ", "3", ...) gets no
    /// token range. The same tokens go into `rewriting`, where the range points.
    static func joiningSpaceTokens(_ timings: [TokenTiming]) -> [TokenTiming] {
        var joined: [TokenTiming] = []
        var spaceBefore = false
        for timing in timings {
            if timing.token.allSatisfy(\.isWhitespace) {
                // An empty token, which the rescorer skips, is no space of its own.
                spaceBefore = spaceBefore || !timing.token.isEmpty
                continue
            }
            let needsSpace = spaceBefore && timing.token.first.map(isWordSeparator) == false
            spaceBefore = false
            joined.append(needsSpace ? TokenTiming(
                token: " " + timing.token,
                tokenId: timing.tokenId,
                startTime: timing.startTime,
                endTime: timing.endTime,
                confidence: timing.confidence,
            ) : timing)
        }
        return joined
    }

    /// Replace each replacement's tokens with one token that spans their time
    /// range and reads as the term. The whitespace before the first token and
    /// the punctuation around the replaced words are kept, so word boundaries
    /// stay put. A sentence end inside or at the edge of the span can move: a
    /// term like "Inc." adds one, and a closing quote after the period hides it.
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
                endTime: ParakeetTokenGrouping.endTime(of: span) ?? last.endTime,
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
