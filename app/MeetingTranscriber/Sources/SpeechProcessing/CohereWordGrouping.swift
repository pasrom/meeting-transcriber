import FluidAudio
import Foundation

/// Turns a Cohere Transcribe result, its text plus its word times, into
/// `TimestampedSegment`s for diarization, echo handling and the two-track merge.
///
/// The text is the source of truth, not the word list. Cohere times only the
/// words that have CTC labels, so punctuation-only words have no entry, and a
/// window with too few frames leaves words untimed (`alignmentError`). Each
/// word time is therefore located in the text, and every piece of text between
/// two located words rides with the word before it. Joining the segments gives
/// back the transcript as the model wrote it, spacing included, whatever the
/// alignment managed. `ParakeetTokenGrouping` is not reused: it joins tokens
/// as they come, which would keep the `▁` of Cohere's token timings in the text
/// and drop every word the aligner did not time.
///
/// Degradation, in order:
/// - A few untimed words between timed ones: the word before them is
///   stretched to the start of the next timed word, the stretch in which
///   they were spoken, so they land in the right place in time and a pause
///   split cannot cut between them and the word that carries them.
/// - A few untimed words before the first or after the last timed word take
///   that word's time.
/// - Either way the segment holding them is marked `timesEstimated`: part of
///   its text has no time of its own. The mark keeps the mute filter and the
///   echo classifier from judging text by a time nobody measured.
/// - A long untimed run, such as a window whose alignment failed in a longer
///   recording, is not carried by a neighbour: that would make one
///   measured-looking segment over the whole gap, sorted in the two-track
///   merge at the time of its carrier. The run becomes segments of its own,
///   one per sentence, spread over the gap it was spoken in (between the
///   timed words around it, from the start of the audio, or to its end) and
///   marked `timesEstimated`. The timed segments around it stay unmarked.
/// - A long run the timed words around it leave next to no time for: the
///   words before it were matched at an earlier occurrence of a repeated
///   word, and move to the occurrence right before the next timed word
///   (`moveMisplacedAnchors`). If that does not give the run time, it rides
///   on its neighbour like a short run, so no estimate has zero length.
/// - No usable time at all: the same estimate over the whole recording,
///   flagged as `estimated`. Coarse, but it keeps the order of speech, which
///   is what the speaker assignment and the two-track merge need; a single
///   whole-recording segment would put every word at second zero and hand it
///   all to one speaker.
enum CohereWordGrouping {
    /// Soft cap per segment, as for Parakeet: short segments give the speaker
    /// assignment something to work with.
    static let maxWordsPerSegment = 20

    /// A silence this long between two words ends a segment even without
    /// punctuation, since a turn change usually sits in one.
    static let pauseSplitSeconds: TimeInterval = 1.0

    struct Result {
        let segments: [TimestampedSegment]
        /// Words of the text that got no time of their own.
        let untimedWords: Int
        /// True when no word could be placed and the times are the estimate.
        let estimated: Bool
    }

    private static let sentenceEnd: Set<Character> = [".", "!", "?", "\u{2026}", "\u{3002}", "\u{FF01}", "\u{FF1F}", "\u{061F}"]

    /// Sentence ends that close a sentence even with text right after them,
    /// as they stand in Japanese and Chinese, written without spaces.
    private static let fullWidthSentenceEnd: Set<Character> = ["\u{3002}", "\u{FF01}", "\u{FF1F}"]

    /// `language` is the language the decode was told, nil for detection. It
    /// decides whether the text is written without spaces (Japanese,
    /// Chinese); with detection the script of the text decides, as in
    /// FluidAudio's aligner.
    static func segments(
        text rawText: String, words: [WordTiming], audioDuration: TimeInterval,
        language: CohereAsrConfig.Language? = nil,
    ) -> Result {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return Result(segments: [], untimedWords: 0, estimated: false) }
        let spaceless = language?.writesWithoutSpaces ?? isMostlySpaceless(text)
        let units = locate(words, in: text, spaceless: spaceless, audioDuration: audioDuration)
        guard !units.isEmpty else {
            return Result(segments: estimate(text, from: 0, to: audioDuration), untimedWords: 0, estimated: true)
        }
        return Result(segments: group(units), untimedWords: units.reduce(0) { $0 + $1.untimedWords }, estimated: false)
    }

    // MARK: - Locating words in the text

    private struct Unit {
        var text: Substring
        var start: TimeInterval
        var end: TimeInterval
        var untimedWords: Int
        /// Untimed words after the unit's own word, before the next timed one.
        var trailingUntimedWords: Int
        /// A long untimed run cut off from its neighbours; it becomes
        /// estimated segments over `start ..< end`, the gap around it.
        var isUntimedRun = false
    }

    private typealias Anchor = (range: Range<String.Index>, timing: WordTiming, word: String)

    private static func locate(
        _ words: [WordTiming], in text: String, spaceless: Bool, audioDuration: TimeInterval,
    ) -> [Unit] {
        var anchors: [Anchor] = []
        var cursor = text.startIndex
        let cleaned = words.map { timing in
            timing.word.replacingOccurrences(of: "\u{2581}", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        for (index, timing) in words.enumerated() {
            let word = cleaned[index]
            guard !word.isEmpty else { continue }
            let followers = cleaned[(index + 1)...].lazy.filter { !$0.isEmpty }.prefix(reanchorRun - 1)
            guard let range = find(word, in: text, from: cursor, spaceless: spaceless)
                ?? reanchor(word, followers: Array(followers), in: text, from: cursor, spaceless: spaceless)
            else { continue }
            anchors.append((range, timing, word))
            cursor = range.upperBound
        }
        moveMisplacedAnchors(&anchors, in: text, spaceless: spaceless)

        var units: [Unit] = []
        var previousStart = 0.0
        for (offset, anchor) in anchors.enumerated() {
            var from = offset == 0 ? text.startIndex : anchor.range.lowerBound
            let to = offset + 1 < anchors.count ? anchors[offset + 1].range.lowerBound : text.endIndex
            let start = max(anchor.timing.startTime, previousStart)
            previousStart = start
            let end = max(anchor.timing.endTime, start)
            let nextStart = offset + 1 < anchors.count
                ? max(anchors[offset + 1].timing.startTime, start) : max(audioDuration, end)
            let head = text[from ..< anchor.range.lowerBound]
            if splitsOff(head, seconds: start, spaceless: spaceless) {
                let wordStart = includingOpeningMarks(anchor.range.lowerBound, in: head)
                units.append(untimedRun(text[from ..< wordStart]))
                from = wordStart
            }
            let leading = countWords(in: text[from ..< anchor.range.lowerBound])
            let tail = text[anchor.range.upperBound ..< to]
            let cut = splitsOff(tail, seconds: nextStart - end, spaceless: spaceless)
                ? firstWord(in: tail, spaceless: spaceless) : nil
            let trailing = cut == nil ? countWords(in: tail) : 0
            units.append(Unit(
                text: text[from ..< (cut ?? to)],
                start: start,
                end: end,
                untimedWords: leading + trailing,
                trailingUntimedWords: trailing,
            ))
            if let cut { units.append(untimedRun(text[cut ..< to])) }
        }
        for index in units.indices.dropLast() where units[index].trailingUntimedWords > 0 {
            units[index].end = max(units[index].end, units[index + 1].start)
        }
        // A run spans the gap it sits in: from the end of the word before it
        // (or the start of the audio) to the start of the next timed word (or
        // the end of the audio), never before the word before it starts.
        for index in units.indices where units[index].isUntimedRun {
            let previous = index > 0 ? units[index - 1] : nil
            let next = index + 1 < units.count ? units[index + 1].start : max(audioDuration, previous?.end ?? 0)
            let start = previous.map { min($0.end, next) } ?? 0
            units[index].start = start
            units[index].end = max(next, start)
        }
        return units
    }

    /// A run of untimed text longer than `find` skips over (`lookaheadWords`)
    /// is not a word the aligner spelled differently but a stretch it left
    /// untimed. Text written without spaces counts its letters and digits,
    /// since there a whole run is one whitespace-separated "word".
    private static func isLongRun(_ run: Substring, spaceless: Bool) -> Bool {
        runLength(run, spaceless: spaceless) > lookaheadWords
    }

    private static func runLength(_ run: Substring, spaceless: Bool) -> Int {
        spaceless ? run.count { $0.isLetter || $0.isNumber } : countWords(in: run)
    }

    /// The least time a run of untimed words can have been spoken in, per
    /// word (per letter or digit in text without spaces). Far below any
    /// speaking rate: it only catches timed words around a run that leave it
    /// next to no time, which means they are placed wrong in the text.
    static let minimumSecondsPerUntimedWord: TimeInterval = 0.1

    /// Slack for the subtraction that gives a run its seconds: 60.90 - 60.00
    /// is 0.8999999999999986, and a gap of exactly the minimum must count.
    private static let timeTolerance: TimeInterval = 1e-6

    private static func hasTime(for run: Substring, seconds: TimeInterval, spaceless: Bool) -> Bool {
        seconds + timeTolerance >= Double(runLength(run, spaceless: spaceless)) * minimumSecondsPerUntimedWord
    }

    /// A long run with time of its own becomes estimated segments of its own.
    /// One the timed words around it leave no time for rides on its
    /// neighbour like a short run, so no estimate ever has zero length.
    private static func splitsOff(_ run: Substring, seconds: TimeInterval, spaceless: Bool) -> Bool {
        isLongRun(run, spaceless: spaceless) && hasTime(for: run, seconds: seconds, spaceless: spaceless)
    }

    /// Where the untimed text after a matched word starts: punctuation that
    /// closes the matched word stays with it, a mark that opens the next one
    /// (a sign, an opening bracket or quote, a currency symbol) goes with the
    /// run. Spaced text cuts at a whitespace, which already does both.
    private static func firstWord(in tail: Substring, spaceless: Bool) -> String.Index? {
        if spaceless {
            return tail.firstIndex { $0.isLetter || $0.isNumber }.map { includingOpeningMarks($0, in: tail) }
        }
        return tail.split(whereSeparator: \.isWhitespace).first(where: containsWordCharacter)?.startIndex
    }

    /// `index` moved back over the opening marks written right before it,
    /// but not out of `scope`.
    private static func includingOpeningMarks(_ index: String.Index, in scope: Substring) -> String.Index {
        var start = index
        while start > scope.startIndex, isOpeningMark(at: scope.index(before: start), in: scope.base) {
            start = scope.index(before: start)
        }
        return start
    }

    /// A straight quote looks the same opening and closing: it opens where
    /// an even number of the same mark comes before it in the text, so the
    /// one closing `"了解"` stays with the word it closes.
    private static func isOpeningMark(at index: String.Index, in text: String) -> Bool {
        let character = text[index]
        if character == "\"" || character == "'" {
            return text[..<index].count { $0 == character }.isMultiple(of: 2)
        }
        switch character.unicodeScalars.first?.properties.generalCategory {
        case .openPunctuation, .initialPunctuation, .currencySymbol, .mathSymbol, .dashPunctuation:
            return true

        default:
            return false
        }
    }

    private static func untimedRun(_ text: Substring) -> Unit {
        Unit(
            text: text, start: 0, end: 0, untimedWords: countWords(in: text), trailingUntimedWords: 0, isUntimedRun: true,
        )
    }

    /// How far past the cursor a word is looked for: this many words, and at
    /// most `lookaheadCharacters` (a spaceless script has no word breaks). A
    /// word not found that close is left untimed; jumping to a far later
    /// occurrence would hand every word in between the time of the word before,
    /// and a miss would scan the rest of the text each time.
    static let lookaheadWords = 8
    static let lookaheadCharacters = 120

    /// A word not found within the lookahead may sit past a run of text the
    /// alignment left untimed, such as a whole window without word times.
    /// The anchor then moves to a far occurrence, at most
    /// `reanchorCharacters` past the cursor (several 35 s windows of speech),
    /// but only where this word and the next `reanchorRun - 1` timed words
    /// follow each other in the text with no untimed word between them. One
    /// word alone recurs too often to move the anchor that far.
    static let reanchorRun = 3
    static let reanchorCharacters = 4000

    /// The next occurrence of `word` at or after `cursor` that starts a word.
    /// First right at the cursor (past whitespace), which is where the next
    /// word normally is; then at a later word start within the lookahead,
    /// skipping untimed words. A spaceless script has no word starts, so there
    /// any occurrence in the window counts.
    ///
    /// In text written without spaces (`spaceless`) every decoder piece is
    /// timed on its own, digits and Latin letters included ("2026" comes as
    /// "20" and "26"), so there any occurrence counts, whatever is next to it.
    private static func find(
        _ word: String, in text: String, from cursor: String.Index, spaceless: Bool,
    ) -> Range<String.Index>? {
        let start = skippingWhitespace(from: cursor, in: text)
        if text[start...].hasPrefix(word) {
            let range = start ..< text.index(start, offsetBy: word.count)
            if spaceless || endsAtBoundary(range, word: word, in: text) { return range }
        }
        return firstWordMatch(word, in: text, from: start, to: lookaheadEnd(from: start, in: text), spaceless: spaceless)
    }

    /// The first occurrence of `word` in `from ..< to` that starts and ends a word.
    private static func firstWordMatch(
        _ word: String, in text: String, from: String.Index, to window: String.Index, spaceless: Bool,
    ) -> Range<String.Index>? {
        var searchFrom = from
        while searchFrom < window, let range = text.range(of: word, range: searchFrom ..< window) {
            let atWordStart = spaceless
                || range.lowerBound == text.startIndex
                || text[text.index(before: range.lowerBound)].isWhitespace
                || isSpaceless(word.first)
            if atWordStart, spaceless || endsAtBoundary(range, word: word, in: text) { return range }
            searchFrom = text.index(after: range.lowerBound)
        }
        return nil
    }

    /// A far occurrence of `word` that the next timed words confirm: each
    /// follows the one before with no untimed word between. Nil when there
    /// are not enough timed words left to confirm one.
    private static func reanchor(
        _ word: String, followers: [String], in text: String, from cursor: String.Index, spaceless: Bool,
    ) -> Range<String.Index>? {
        guard followers.count == reanchorRun - 1 else { return nil }
        let start = skippingWhitespace(from: cursor, in: text)
        let window = text.index(start, offsetBy: reanchorCharacters, limitedBy: text.endIndex) ?? text.endIndex
        var searchFrom = start
        while let candidate = firstWordMatch(word, in: text, from: searchFrom, to: window, spaceless: spaceless) {
            var end = candidate.upperBound
            let confirmed = followers.allSatisfy { follower in
                guard let next = find(follower, in: text, from: end, spaceless: spaceless),
                      countWords(in: text[end ..< next.lowerBound]) == 0
                else { return false }
                end = next.upperBound
                return true
            }
            if confirmed { return candidate }
            searchFrom = text.index(after: candidate.lowerBound)
        }
        return nil
    }

    /// A word the plain lookup matched at an earlier occurrence than the one
    /// its time belongs to ("We" right after "Done." when the aligner timed
    /// the second "We", after a window it left untimed) shows itself only
    /// later: the next timed word sits past a long untimed run, and the run
    /// gets next to no time between the two. Such an anchor moves to where
    /// the same word stands right before the next timed word, together with
    /// the anchors before it that follow it without a pause (`lookaheadWords`
    /// in all at most), as few as make it fit. It moves only if the run,
    /// now before them, then has time of its own; otherwise nothing moves
    /// and the run rides on its neighbour (`splitsOff`).
    private static func moveMisplacedAnchors(_ anchors: inout [Anchor], in text: String, spaceless: Bool) {
        var index = anchors.count - 2
        while index >= 0 {
            let next = anchors[index + 1]
            let run = text[anchors[index].range.upperBound ..< next.range.lowerBound]
            let seconds = next.timing.startTime - anchors[index].timing.endTime
            guard isLongRun(run, spaceless: spaceless), !hasTime(for: run, seconds: seconds, spaceless: spaceless) else {
                index -= 1
                continue
            }
            var first = index
            var placed = relocation(of: first ... index, before: next, anchors: anchors, in: text, spaceless: spaceless)
            while placed.isEmpty, index - first + 1 < lookaheadWords, first > 0,
                  anchors[first].timing.startTime - anchors[first - 1].timing.endTime < pauseSplitSeconds {
                first -= 1
                placed = relocation(of: first ... index, before: next, anchors: anchors, in: text, spaceless: spaceless)
            }
            guard !placed.isEmpty else {
                index -= 1
                continue
            }
            for (offset, range) in placed.enumerated() {
                anchors[first + offset].range = range
            }
            index = first - 1
        }
    }

    /// The new places of the anchors in `block` right before `next`, or none
    /// when the words do not stand there or the run would still lack time.
    private static func relocation(
        of block: ClosedRange<Int>, before next: Anchor, anchors: [Anchor], in text: String, spaceless: Bool,
    ) -> [Range<String.Index>] {
        let words = anchors[block].map(\.word)
        let placed = place(
            words, before: next.range.lowerBound, after: anchors[block.upperBound].range.upperBound,
            in: text, spaceless: spaceless,
        )
        guard !placed.isEmpty else { return [] }
        let before = block.lowerBound > 0 ? anchors[block.lowerBound - 1] : nil
        let run = text[(before?.range.upperBound ?? text.startIndex) ..< placed[0].lowerBound]
        let seconds = anchors[block.lowerBound].timing.startTime - (before?.timing.endTime ?? 0)
        return hasTime(for: run, seconds: seconds, spaceless: spaceless) ? placed : []
    }

    /// Where `words` stand one after the other, with no untimed word between
    /// them, ending right before `end` and starting past `lower`; none when
    /// they do not stand there.
    private static func place(
        _ words: [String], before end: String.Index, after lower: String.Index, in text: String, spaceless: Bool,
    ) -> [Range<String.Index>] {
        var end = end
        var ranges: [Range<String.Index>] = []
        for word in words.reversed() {
            var last: Range<String.Index>?
            var searchFrom = lower
            while let match = firstWordMatch(word, in: text, from: searchFrom, to: end, spaceless: spaceless) {
                last = match
                searchFrom = text.index(after: match.lowerBound)
            }
            guard let last, countWords(in: text[last.upperBound ..< end]) == 0 else { return [] }
            ranges.insert(last, at: 0)
            end = last.lowerBound
        }
        return ranges
    }

    private static func skippingWhitespace(from cursor: String.Index, in text: String) -> String.Index {
        var start = cursor
        while start < text.endIndex, text[start].isWhitespace {
            start = text.index(after: start)
        }
        return start
    }

    private static func lookaheadEnd(from start: String.Index, in text: String) -> String.Index {
        let limit = text.index(start, offsetBy: lookaheadCharacters, limitedBy: text.endIndex) ?? text.endIndex
        var index = start
        var words = 0
        var inWord = false
        while index < limit {
            let isSpace = text[index].isWhitespace
            if !isSpace, !inWord {
                words += 1
                if words > lookaheadWords { return index }
            }
            inWord = !isSpace
            index = text.index(after: index)
        }
        return limit
    }

    private static func endsAtBoundary(_ range: Range<String.Index>, word: String, in text: String) -> Bool {
        guard range.upperBound < text.endIndex else { return true }
        let next = text[range.upperBound]
        return !(next.isLetter || next.isNumber) || isSpaceless(next) || isSpaceless(word.last)
    }

    /// Whether most letters of `text` are Han or kana, the test FluidAudio's
    /// aligner applies with the language detected.
    private static func isMostlySpaceless(_ text: String) -> Bool {
        var letters = 0
        var spacelessLetters = 0
        for character in text where character.isLetter {
            letters += 1
            if isSpaceless(character) { spacelessLetters += 1 }
        }
        return letters > 0 && 2 * spacelessLetters > letters
    }

    /// Han, kana: scripts written without spaces between words.
    private static func isSpaceless(_ character: Character?) -> Bool {
        guard let scalar = character?.unicodeScalars.first else { return false }
        switch scalar.value {
        case 0x3040 ... 0x30FF, 0x3400 ... 0x4DBF, 0x4E00 ... 0x9FFF, 0xF900 ... 0xFAFF, 0xFF66 ... 0xFF9F:
            return true

        default:
            return false
        }
    }

    private static func containsWordCharacter(_ token: Substring) -> Bool {
        token.contains { $0.isLetter || $0.isNumber }
    }

    private static func countWords(in leftover: Substring) -> Int {
        leftover.split(whereSeparator: \.isWhitespace).count(where: containsWordCharacter)
    }

    // MARK: - Grouping

    private static func group(_ units: [Unit]) -> [TimestampedSegment] {
        var segments: [TimestampedSegment] = []
        var current: [Unit] = []
        for (index, unit) in units.enumerated() {
            if unit.isUntimedRun {
                if let segment = makeSegment(current) { segments.append(segment) }
                current = []
                segments += estimate(String(unit.text), from: unit.start, to: unit.end)
                continue
            }
            current.append(unit)
            let trimmed = unit.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let endsSentence = trimmed.last.map { sentenceEnd.contains($0) } ?? false
            let pauseFollows = index + 1 < units.count && units[index + 1].start - unit.end >= pauseSplitSeconds
            if endsSentence || pauseFollows || current.count >= maxWordsPerSegment {
                if let segment = makeSegment(current) { segments.append(segment) }
                current = []
            }
        }
        if let segment = makeSegment(current) { segments.append(segment) }
        return segments
    }

    private static func makeSegment(_ units: [Unit]) -> TimestampedSegment? {
        guard let first = units.first else { return nil }
        let text = units.map { String($0.text) }.joined().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let end = units.map(\.end).max() ?? first.end
        let carriesUntimedWords = units.contains { $0.untimedWords > 0 }
        return TimestampedSegment(start: first.start, end: end, text: text, timesEstimated: carriesUntimedWords)
    }

    // MARK: - Estimate

    /// One segment per sentence, spread over `from ... to` by length.
    /// Sentences end at a run of sentence-end marks followed by a space or
    /// the end of the text, so "3.14" and "..." stay whole; a full-width mark
    /// ends one even with text right after it.
    private static func estimate(_ text: String, from: TimeInterval, to: TimeInterval) -> [TimestampedSegment] {
        var sentences: [String] = []
        var current = ""
        let characters = Array(text)
        for (index, character) in characters.enumerated() {
            current.append(character)
            guard sentenceEnd.contains(character) else { continue }
            let next = index + 1 < characters.count ? characters[index + 1] : nil
            if let next, sentenceEnd.contains(next) { continue }
            if next == nil || next?.isWhitespace == true || fullWidthSentenceEnd.contains(character) {
                sentences.append(current)
                current = ""
            }
        }
        sentences.append(current)
        let trimmed = sentences.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let total = Double(trimmed.reduce(0) { $0 + $1.count })
        let span = max(to - from, 0)
        var start = from
        return trimmed.map { sentence in
            let end = total > 0 ? start + span * Double(sentence.count) / total : start
            defer { start = end }
            return TimestampedSegment(start: start, end: end, text: sentence, timesEstimated: true)
        }
    }
}
