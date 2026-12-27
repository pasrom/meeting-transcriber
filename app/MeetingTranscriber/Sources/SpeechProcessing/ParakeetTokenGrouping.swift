import FluidAudio
import Foundation

/// Pure token-grouping logic for Parakeet ASR output.
///
/// Extracted from `ParakeetEngine` so the segmentation rules (sentence-end
/// punctuation, pauses, soft 20-token cap) can be unit-tested without loading a model.
enum ParakeetTokenGrouping {
    /// Target maximum tokens per segment before splitting at the next word boundary.
    ///
    /// The cap is soft because Parakeet can emit partial-word tokens. Splitting
    /// immediately at the token limit can turn `normally` into `norm ally` when
    /// segment texts are joined later.
    static let maxTokensPerSegment = 20

    /// The longest duration the decoder predicts for a token: four frames of 80 ms.
    private static let longestTokenSeconds: TimeInterval = 0.32

    private static let whitespace = CharacterSet.whitespacesAndNewlines

    /// Group token-level timings into sentence-level `TimestampedSegment`s.
    ///
    /// Ends a segment at sentence-terminating punctuation (`! ?`, and a period
    /// unless `SentencePeriod` finds it inside a number or an abbreviation),
    /// and at a word boundary before a pause (`TimestampedSegment.pauseSplitSeconds`) or after
    /// `maxTokensPerSegment` tokens.
    /// A whitespace-only token separates two words, since the v3 vocabulary has
    /// no token such as " 1" or " Ö", but does not count toward the cap.
    static func groupIntoSegments(_ timings: [TokenTiming]) -> [TimestampedSegment] {
        var segments: [TimestampedSegment] = []
        var group: [TokenTiming] = []
        var tokensInGroup = 0

        for (index, timing) in timings.enumerated() {
            let token = timing.token
            group.append(timing)
            guard !isBlank(token) else { continue }
            tokensInGroup += 1

            let nextBoundary = nextTokenBoundary(after: index, in: timings)
            let atWordBoundary = isWordBoundary(
                after: token,
                before: nextBoundary.next?.token,
                hasWhitespaceSeparator: nextBoundary.hasWhitespaceSeparator,
            )
            let endsSentence = token.hasSuffix("!") || token.hasSuffix("?") || token.hasSuffix(".")
                && SentencePeriod.endsSentence(
                    group.map(\.token).joined(),
                    before: nextWord(after: index, in: timings),
                    isSeparated: atWordBoundary,
                )
            let pauseFollows = nextBoundary.next.map { isPause(from: speechEnd(of: group[...]), to: $0.startTime) } ?? false
            if endsSentence || atWordBoundary && (pauseFollows || tokensInGroup >= maxTokensPerSegment) {
                if let seg = makeSegment(from: group) { segments.append(seg) }
                group = []
                tokensInGroup = 0
            }
        }
        if let seg = makeSegment(from: group) { segments.append(seg) }

        return segments
    }

    /// Build a `TimestampedSegment` from a contiguous group of token timings.
    /// Whitespace runs become one space, and whitespace-only tokens at either
    /// end do not stretch the segment's times. Neither does punctuation timed
    /// after a pause: the model can place it right before the next words.
    /// Returns nil if `timings` is empty or yields an all-whitespace text.
    static func makeSegment(from timings: [TokenTiming]) -> TimestampedSegment? {
        guard let first = timings.first(where: { !isBlank($0.token) }), let end = endTime(of: timings[...]) else { return nil }
        let text = timings.map(\.token).joined().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return TimestampedSegment(start: first.startTime, end: end, text: text)
    }

    /// Where `timings` end, without punctuation the model timed after a pause.
    /// Nil when all of them are blank.
    static func endTime(of timings: ArraySlice<TokenTiming>) -> TimeInterval? {
        guard let last = timings.last(where: { !isBlank($0.token) }) else { return nil }
        if let speechEnd = speechEnd(of: timings), isPause(from: speechEnd, to: last.startTime) { return speechEnd }
        return last.endTime
    }

    /// `timings` without the silence FluidAudio counts to a token it has no
    /// duration for: it ends such a token where the next one starts. Only where
    /// that would hide a pause. Runs before vocabulary replacements, whose
    /// tokens span several words and may be longer.
    static func trimmingPaddedEnds(_ timings: [TokenTiming]) -> [TokenTiming] {
        timings.map { timing in
            let spokenEnd = timing.startTime + longestTokenSeconds
            guard isPause(from: spokenEnd, to: timing.endTime) else { return timing }
            return TokenTiming(
                token: timing.token,
                tokenId: timing.tokenId,
                startTime: timing.startTime,
                endTime: spokenEnd,
                confidence: timing.confidence,
            )
        }
    }

    private static func isPause(from end: TimeInterval?, to start: TimeInterval) -> Bool {
        end.map { start - $0 >= TimestampedSegment.pauseSplitSeconds } ?? false
    }

    /// Where the last token with more than punctuation in it ends.
    private static func speechEnd(of timings: ArraySlice<TokenTiming>) -> TimeInterval? {
        timings.last { $0.token.contains { !$0.isWhitespace && !$0.isPunctuation } }?.endTime
    }

    private static func isBlank(_ token: String) -> Bool {
        token.trimmingCharacters(in: whitespace).isEmpty
    }

    private static func nextTokenBoundary(
        after index: Int,
        in timings: [TokenTiming],
    ) -> (next: TokenTiming?, hasWhitespaceSeparator: Bool) {
        var hasWhitespaceSeparator = false
        var nextIndex = index + 1

        while nextIndex < timings.count {
            let token = timings[nextIndex].token
            if isBlank(token) {
                hasWhitespaceSeparator = hasWhitespaceSeparator
                    || token.unicodeScalars.contains(where: whitespace.contains)
                nextIndex += 1
                continue
            }
            return (timings[nextIndex], hasWhitespaceSeparator)
        }

        return (nil, hasWhitespaceSeparator)
    }

    /// The word that follows `index`, put together from its tokens.
    private static func nextWord(after index: Int, in timings: [TokenTiming]) -> String? {
        var word = ""
        for timing in timings[(index + 1)...] {
            let startsWord = timing.token.first?.isWhitespace == true
            if startsWord, !word.isEmpty { break }
            word += timing.token.trimmingCharacters(in: whitespace)
        }
        return word.isEmpty ? nil : word
    }

    private static func isWordBoundary(
        after token: String,
        before nextToken: String?,
        hasWhitespaceSeparator: Bool,
    ) -> Bool {
        if hasWhitespaceSeparator { return true }
        guard let nextToken else { return true }
        return token.unicodeScalars.last.map(whitespace.contains) == true
            || nextToken.unicodeScalars.first.map(whitespace.contains) == true
    }
}
