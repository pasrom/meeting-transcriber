import CoreML
import WhisperKit

/// Times WhisperKit's segments by their words and changes nothing else.
///
/// WhisperKit's own `wordTimestamps` option also acts on the decoding: it drops
/// a segment whose words take no time, and moves the next window past the last
/// word, so text is lost with it. This runs the same alignment on a decoded
/// window after WhisperKit has cut its segments and set where the next one
/// begins, with that option off. The words come out as they do without times.
///
/// One word can still be on the wrong side of a silence. The mute filter
/// (`removingMuted`) drops what was said in a mute, so each segment timed by its
/// words also says between which moments they can lie (`within`).
struct WordTimedSegmentSeeker: SegmentSeeking {
    /// Set while a result is decoded whose times nobody reads (live captions).
    @TaskLocal static var isOff = false

    /// WhisperKit's own, which cuts, seeks and aligns.
    var seeker: any SegmentSeeking = SegmentSeeker()

    func findSeekPointAndSegments( // swiftlint:disable:this function_parameter_count
        decodingResult: DecodingResult, options: DecodingOptions, allSegmentsCount: Int, currentSeek: Int,
        segmentSize: Int, sampleRate: Int, timeToken: Int, specialToken: Int, tokenizer: any WhisperTokenizer,
    ) -> (Int, [TranscriptionSegment]?) { // swiftlint:disable:this discouraged_optional_collection
        let (nextSeek, found) = seeker.findSeekPointAndSegments(
            decodingResult: decodingResult, options: options, allSegmentsCount: allSegmentsCount,
            currentSeek: currentSeek, segmentSize: segmentSize, sampleRate: sampleRate, timeToken: timeToken,
            specialToken: specialToken, tokenizer: tokenizer,
        )
        guard !Self.isOff, let segments = found else { return (nextSeek, found) }
        let tokens = Array(decodingResult.tokens.prefix { $0 != tokenizer.specialTokens.endToken })
        let aligned = try? alignedWords(
            tokens, of: decodingResult, options: options, seek: currentSeek, segmentSize: segmentSize, tokenizer: tokenizer,
        )
        // To the end of what was heard, which can lie past the next window's start (`WhisperKitEngine.inOrder`).
        let window = Float(currentSeek) / Float(sampleRate) ... Float(currentSeek + segmentSize) / Float(sampleRate)
        let words = Self.grouped(aligned ?? [], by: segments, specialToken: specialToken)
        let isOpen = words.indices.map { $0 == words.count - 1 && tokens.last.map { $0 < specialToken } == true }
        var timed = Self.timed(
            segments, by: zip(words, isOpen).map(Self.withoutSilences), window: window, specialToken: specialToken,
        )
        for index in timed.indices where timed[index].words != nil {
            if Self.isGuess(words[index], closingStamp: segments[index].end) { timed[index].words = [] }
            timed[index].words?.insert(Self.within(segments[index], words[index], window: window), at: 0)
        }
        return (nextSeek, timed)
    }

    // MARK: - Where the words are

    /// The words of a window with the time each was heard at, one right after
    /// the other.
    ///
    /// WhisperKit gets the window as one segment and as if speech had gone on
    /// until it, because it moves the first two words of a segment after a pause:
    /// at "Ja, [8 s] weiter" it takes the comma for a long word and "Ja" into
    /// the silence. The end token is left out, as the decoder never writes where
    /// it listened for that one, and the row holds what an earlier window left.
    /// No marks to merge, as each is a word of its own in what follows.
    private func alignedWords( // swiftlint:disable:this function_parameter_count
        _ tokens: [Int], of result: DecodingResult, options: DecodingOptions, seek: Int, segmentSize: Int,
        tokenizer: any WhisperTokenizer,
    ) throws -> [WordTiming] {
        guard let weights = result.cache?.alignmentWeights else { return [] }
        let whole = TranscriptionSegment(
            start: Float(seek) / Float(WhisperKit.sampleRate), end: .infinity, tokens: tokens,
            tokenLogProbs: Array(result.tokenLogProbs.prefix(tokens.count)),
        )
        let aligned = try seeker.addWordTimestamps(
            segments: [whole], alignmentWeights: weights, tokenizer: SpacedTokenizer(tokenizer: tokenizer), seek: seek,
            segmentSize: segmentSize, prependPunctuations: "", appendPunctuations: "", lastSpeechTimestamp: .infinity,
            options: options, timings: TranscriptionTimings(),
        )
        return (aligned?.first?.words ?? []).map { word in
            var word = word
            if word.word.hasSuffix(" ") { word.word.removeLast() }
            return word
        }
    }

    /// The alignment gives a silence to one of the words around it: to the first
    /// of a sentence what lies before it, to any other what follows. So a word
    /// longer than it is ever spoken is cut to that. Not so for a first word that
    /// is also the last thing in the window: it has all that follows, whatever
    /// lay before.
    private static func withoutSilences(_ words: [WordTiming], isOpen: Bool) -> [WordTiming] {
        words.indices.map { index in
            var word = words[index]
            guard word.isSpoken, word.duration > word.longest else { return word }
            let before = opensSentence(index, in: words) && !(isOpen && index == words.count - 1)
            if before {
                word.start = word.end - word.longest
            } else {
                word.end = word.start + word.longest
            }
            return word
        }
    }

    private static func opensSentence(_ index: Int, in words: [WordTiming]) -> Bool {
        index == 0 || [".", "?", "!", "。", "？", "！"].contains(words[index - 1].word)
    }

    /// Whether the word is alone in its segment, with more than a second of silence
    /// that it can be on either side of: Whisper's closing stamp says something else
    /// than its end.
    private static func isGuess(_ words: [WordTiming], closingStamp: Float) -> Bool {
        let pause = Float(TimestampedSegment.pauseSplitSeconds)
        let spoken = words.filter(\.isSpoken)
        guard spoken.count == 1, spoken[0].duration > spoken[0].longest + pause else { return false }
        return abs(closingStamp - spoken[0].end) > pause
    }

    /// Between which moments the words of a segment lie, as an entry without text
    /// before them (`TimestampedSegment.heardWithin`): where Whisper stamped it, and
    /// where the alignment has its words with all the silence it gave them. One of
    /// the two can be wrong, and on which side of a silence a word was neither can
    /// say. The marks at its edges count, since the alignment can give a word no
    /// length and its time to the mark beside it. Stamps that do not span anything
    /// say nothing: the words can be anywhere in the window.
    private static func within(_ segment: TranscriptionSegment, _ words: [WordTiming], window: ClosedRange<Float>) -> WordTiming {
        var (start, end) = (window.lowerBound, window.upperBound)
        if segment.start < segment.end {
            start = min(max(start, min(segment.start, words.first?.start ?? end)), end)
            end = min(max(start, max(segment.end, words.last?.end ?? start)), end)
        }
        return WordTiming(word: "", tokens: [], start: start, end: end, probability: 0)
    }

    /// The words of each segment, by their tokens.
    private static func grouped(
        _ words: [WordTiming], by segments: [TranscriptionSegment], specialToken: Int,
    ) -> [[WordTiming]] {
        var words = words[...]
        return segments.map { segment in
            var missing = segment.tokens.count { $0 < specialToken }
            let own = words.prefix { word in
                defer { missing -= word.tokens.count }
                return missing > 0
            }
            words = words.dropFirst(own.count)
            return Array(own)
        }
    }

    // MARK: - From words to segments

    /// Each segment from its first to its last spoken word, with `words` set.
    ///
    /// One whose words do not make sense keeps the times it had and gets no
    /// words. Where those would break the order it goes between its neighbours,
    /// with an empty list of words to say that its time is a guess. All come out
    /// in order, each with a length, none past the end of `window`.
    static func timed(
        _ segments: [TranscriptionSegment], by words: [[WordTiming]], window: ClosedRange<Float>, specialToken: Int,
    ) -> [TranscriptionSegment] {
        var previousEnd = window.lowerBound
        let heard = zip(segments, words).map { segment, words -> ClosedRange<Float>? in
            let spoken = words.filter(\.isSpoken)
            guard let start = spoken.first?.start, let end = spoken.last?.end,
                  words.flatMap(\.tokens) == segment.tokens.filter({ $0 < specialToken }),
                  start < end, start >= previousEnd, start < window.upperBound
            else { return nil }
            previousEnd = end
            return start ... end
        }
        let spans = inOrder(heard, else: segments.map { ($0.start, $0.end) }, window: window)
        return segments.indices.map { index in
            var segment = segments[index]
            let span = spans[index]
            if heard[index] != nil {
                var low = span.start
                segment.words = words[index].map { word in
                    var word = word
                    word.start = min(max(word.start, low), span.end)
                    word.end = min(max(word.end, word.start), span.end)
                    low = word.end
                    return word
                }
            } else if span != (segment.start, segment.end) {
                segment.words = []
            }
            (segment.start, segment.end) = span
            return segment
        }
    }

    private static func inOrder(
        _ heard: [ClosedRange<Float>?], else own: [(start: Float, end: Float)], window: ClosedRange<Float>,
    ) -> [(start: Float, end: Float)] {
        var low = window.lowerBound
        var spans = heard.indices.map { index -> (start: Float, end: Float) in
            if let span = heard[index] {
                low = span.upperBound
                return (span.lowerBound, span.upperBound)
            }
            let high = max(low, heard[index...].lazy.compactMap(\.self).first?.lowerBound ?? window.upperBound)
            var (start, end) = (min(max(own[index].start, low), high), min(max(own[index].end, low), high))
            if start >= end { // Beside its neighbours: as long as it was, as far as there is room.
                let length = min(max(0, own[index].end - own[index].start), high - low)
                start = min(start, high - length)
                end = start + length
            }
            low = end
            return (start, end)
        }
        // A length for those that found no room, from the segments around them.
        let least = min(WhisperKit.secondsPerTimeToken, (window.upperBound - window.lowerBound) / Float(spans.count + 1))
        low = window.lowerBound
        for index in spans.indices {
            spans[index].start = max(spans[index].start, low)
            spans[index].end = max(spans[index].end, spans[index].start + least)
            low = spans[index].end
        }
        var high = window.upperBound
        for index in spans.indices.reversed() {
            spans[index].end = min(spans[index].end, high)
            spans[index].start = max(window.lowerBound, min(spans[index].start, spans[index].end - least))
            high = spans[index].start
        }
        return spans
    }

    func addWordTimestamps( // swiftlint:disable:this function_parameter_count
        segments: [TranscriptionSegment], alignmentWeights: MLMultiArray, tokenizer: any WhisperTokenizer, seek: Int,
        segmentSize: Int, prependPunctuations: String, appendPunctuations: String, lastSpeechTimestamp: Float,
        options: DecodingOptions, timings: TranscriptionTimings,
    ) throws -> [TranscriptionSegment]? { // swiftlint:disable:this discouraged_optional_collection
        try seeker.addWordTimestamps(
            segments: segments, alignmentWeights: alignmentWeights, tokenizer: tokenizer, seek: seek,
            segmentSize: segmentSize, prependPunctuations: prependPunctuations, appendPunctuations: appendPunctuations,
            lastSpeechTimestamp: lastSpeechTimestamp, options: options, timings: timings,
        )
    }
}

/// WhisperKit moves a long word after a full stop to its end, before anything
/// here sees when it was heard, and shortens a long full stop. It knows them by
/// their text, so each word gets a space behind it that `alignedWords` takes off.
private struct SpacedTokenizer: WhisperTokenizer {
    let tokenizer: any WhisperTokenizer

    var specialTokens: SpecialTokens {
        tokenizer.specialTokens
    }

    var allLanguageTokens: Set<Int> {
        tokenizer.allLanguageTokens
    }

    func encode(text: String) -> [Int] {
        tokenizer.encode(text: text)
    }

    func decode(tokens: [Int]) -> String {
        tokenizer.decode(tokens: tokens)
    }

    func convertTokenToId(_ token: String) -> Int? {
        tokenizer.convertTokenToId(token)
    }

    func convertIdToToken(_ id: Int) -> String? {
        tokenizer.convertIdToToken(id)
    }

    func splitToWordTokens(tokenIds: [Int]) -> (words: [String], wordTokens: [[Int]]) {
        let (words, tokens) = tokenizer.splitToWordTokens(tokenIds: tokenIds)
        return (words.map { $0 + " " }, tokens)
    }
}
