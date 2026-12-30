import Foundation
import WhisperKit

/// Turning WhisperKit's output into transcript segments. Pure, so the failure
/// rules and the hallucination filter can be tested without a model.
extension WhisperKitEngine {
    /// Segments for one file's decode result. WhisperKit catches whatever its
    /// decode throws into the `Result`, so returning `[]` here would report a
    /// model or audio-load error as "Empty transcript". A cancellation stays a
    /// `CancellationError`; a missing result counts as a failure.
    static func segments(from result: Result<[TranscriptionResult], any Error>?) throws -> [TimestampedSegment] {
        guard let result else {
            throw TranscriptionError.transcriptionFailed(
                underlying: WhisperError.transcriptionFailed("the decoder returned no result"),
            )
        }
        do {
            return try filteredSegments(result.get())
        } catch let cancellation as CancellationError {
            throw cancellation
        } catch {
            throw TranscriptionError.transcriptionFailed(underlying: error)
        }
    }

    /// Strip Whisper tokens and drop empty text and consecutive repeats (a
    /// common hallucination). Shared by the file and the live-caption path. The
    /// repeats are WhisperKit's segments, not the pieces one is cut into: two
    /// "Ja." of one segment were in the transcript before the cut and stay.
    static func filteredSegments(_ results: [TranscriptionResult]) -> [TimestampedSegment] {
        var segments: [TimestampedSegment] = []
        var lastText = ""
        for segment in results.flatMap(\.segments) {
            let text = stripWhisperTokens(segment.text).trimmingCharacters(in: .whitespaces)
            if text.isEmpty || text == lastText { continue }
            lastText = text
            segments += splitAtPauses(segment, text: text)
        }
        return inOrder(segments)
    }

    /// Whisper can write down speech from behind its last stamp, where the next
    /// window begins, and hear it again there. The word times put both where they
    /// were spoken, one over the other; the first one then ends where the second
    /// begins, and right before it if it began later. With most of its time gone,
    /// what is left is a guess. All stay between the first start and the last end.
    /// Moving a segment moves no words, so the mute filter gets the time it had.
    private static func inOrder(_ found: [TimestampedSegment]) -> [TimestampedSegment] {
        var segments = found
        let (first, last) = (segments.map(\.start).min() ?? 0, segments.map(\.end).max() ?? 0)
        let least = min(TimeInterval(WhisperKit.secondsPerTimeToken), (last - first) / TimeInterval(segments.count + 1))
        var next = TimeInterval.infinity
        for index in segments.indices.reversed() {
            let (start, end) = (segments[index].start, segments[index].end)
            if end > next {
                segments[index].end = next
                segments[index].start = min(start, next - least)
            }
            next = segments[index].start
        }
        var low = first
        for index in segments.indices where segments[index].start < low {
            segments[index].start = low
            segments[index].end = max(segments[index].end, low + least)
            low = segments[index].end
        }
        for (index, own) in found.enumerated() where (own.start, own.end) != (segments[index].start, segments[index].end) {
            let left = min(own.end, segments[index].end) - max(own.start, segments[index].start)
            if left < TimestampedSegment.maxMutedShare * (own.end - own.start) { segments[index].timesEstimated = true }
            segments[index].heardWithin = own.heardWithin ?? min(own.start, own.end) ... max(own.start, own.end)
        }
        return segments
    }

    /// One segment, or several where its words are a pause apart
    /// (`TimestampedSegment.pauseSplitSeconds`), as with the other engines.
    /// Whole when it has no word times, or when its words do not add up to its
    /// text, so that no text is lost to a time. A segment whose place is a guess
    /// (`WordTimedSegmentSeeker`) has no words but the entry that says between
    /// which moments they lie. All pieces get that one.
    private static func splitAtPauses(_ segment: TranscriptionSegment, text: String) -> [TimestampedSegment] {
        var words = segment.words ?? []
        let within = words.first.flatMap { $0.word.isEmpty ? words.removeFirst() : nil }
        var pieces = [TimestampedSegment(
            start: TimeInterval(segment.start), end: TimeInterval(segment.end), text: text,
            timesEstimated: segment.words != nil && words.isEmpty,
        )]
        pieces[0].heardWithin = within.map { TimeInterval($0.start) ... TimeInterval($0.end) }
        guard joined(words[...]) == text else { return pieces }

        var firstWord = 0
        var lastSpoken: Int?
        for index in words.indices where words[index].isSpoken {
            let between = lastSpoken.map { words[($0 + 1) ... index] } ?? []
            let space = between.firstIndex { $0.word.hasPrefix(" ") }
            if let last = lastSpoken, isPause(from: words[last], to: words[index], atSpace: space != nil) {
                // A mark before the word, such as an opening quote, goes with the word.
                let cut = space ?? between.firstIndex(where: \.opens) ?? index
                // A word can come without a length, and a piece may not: the pause has room for it.
                let least = TimeInterval(WhisperKit.secondsPerTimeToken)
                let current = pieces.count - 1
                pieces[current].end = max(TimeInterval(words[last].end), pieces[current].start + least)
                pieces[current].text = joined(words[firstWord ..< cut])
                pieces[current].timesEstimated = isStray(words[firstWord ..< cut])
                pieces.append(TimestampedSegment(
                    start: min(TimeInterval(words[index].start), TimeInterval(segment.end) - least),
                    end: TimeInterval(segment.end), text: joined(words[cut...]),
                ))
                pieces[current + 1].heardWithin = pieces[current].heardWithin
                firstWord = cut
            }
            lastSpoken = index
        }
        if firstWord > 0, isCutOff(words[firstWord...]) { pieces[pieces.count - 1].timesEstimated = true }
        return pieces
    }

    /// Word times are whole hundredths of a second in `Float`, where 2.08 - 1.08
    /// is just under a second. Two pieces a short pause apart are put together
    /// again with a space for the same speaker (`mergeConsecutiveSpeakers`), so
    /// text written without one there is cut only where they stay apart.
    private static func isPause(from last: WordTiming, to next: WordTiming, atSpace: Bool) -> Bool {
        let pause = (TimeInterval(next.start - last.end) * 100).rounded() / 100
        return pause >= TimestampedSegment.pauseSplitSeconds
            && (atSpace || pause > DiarizationProcess.mergeGapThreshold)
    }

    /// After a long silence the alignment can put the first word or two of what
    /// comes next somewhere in it, which looks like a pause in mid-sentence.
    private static func isStray(_ words: ArraySlice<WordTiming>) -> Bool {
        isCutOff(words)
            || (words.count { $0.isSpoken } <= 2 && joined(words).last.map { $0.isLetter || $0.isNumber } == true)
    }

    /// A word alone between two pauses, with a silence cut off: it can have been
    /// spoken on the other side of that.
    private static func isCutOff(_ words: ArraySlice<WordTiming>) -> Bool {
        let spoken = words.filter(\.isSpoken)
        return spoken.count == 1 && spoken[0].duration > spoken[0].longest - 0.005
    }

    private static func joined(_ words: ArraySlice<WordTiming>) -> String {
        words.map(\.word).joined().trimmingCharacters(in: .whitespaces)
    }
}

extension WordTiming {
    /// False for a punctuation mark, whose time is the silence around it.
    var isSpoken: Bool {
        word.contains { $0.isLetter || $0.isNumber }
    }

    /// Seconds, at least twice the median measured. A digit is a word of its own.
    /// Half a step off the 0.02 s the alignment counts in, so a word cut to it
    /// can be told from one that is as long.
    var longest: Float {
        word.reduce(Float(0.21)) { $0 + ($1.isNumber ? 0.8 : $1.isLetter ? 0.1 : 0) }
    }

    /// An opening quote or bracket, as in "你好「谢谢」".
    fileprivate var opens: Bool {
        guard let category = word.unicodeScalars.first?.properties.generalCategory else { return false }
        return category == .openPunctuation || category == .initialPunctuation
    }
}
