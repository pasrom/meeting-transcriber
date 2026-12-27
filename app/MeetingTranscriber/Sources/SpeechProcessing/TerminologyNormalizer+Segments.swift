/// Applying the rules to transcript segments. Apart from `TerminologyNormalizer`
/// because the rules themselves are plain text that `AppSettings` validates,
/// while segments are transcription output.
import Core
import Foundation

package extension TerminologyNormalizer {
    /// The same segments with their text normalised, also where an engine cut a
    /// phrase between two of them. Copy-and-mutate, never a memberwise rebuild:
    /// a rebuild resets every field it does not name, and here that was
    /// `suppressed`, which put the loudspeaker copies that echo de-duplication
    /// had marked back into the transcript.
    ///
    /// Times and speakers stay as they are. Only words of a cut phrase change
    /// segment, and a segment that held nothing else is dropped, its time going
    /// to the one that took them. Call it with the segments on the timeline of
    /// the recording: a removed pause would make strangers look adjacent.
    func normalize(_ segments: [TimestampedSegment]) -> [TimestampedSegment] {
        guard !isEmpty else { return segments }
        var result: [TimestampedSegment?] = segments
        for run in Self.phraseRuns(in: segments) {
            var kept: Int?
            var emptied: Int?
            for (index, part) in zip(run, normalize(joining: run.map { segments[$0].text })) {
                var segment = segments[index]
                segment.text = part.text
                if part.text.isBlank, !segments[index].text.isBlank {
                    result[index] = nil
                    if part.gaveWordsBack, let kept, let end = result[kept]?.end {
                        result[kept]?.end = max(end, segment.end)
                    } else {
                        emptied = emptied ?? index
                    }
                    continue
                }
                // It takes the place of the emptied one, so the order by start holds.
                let slot = emptied ?? index
                segment.start = min(segment.start, segments[slot].start)
                result[index] = nil
                result[slot] = segment
                kept = slot
                emptied = nil
            }
        }
        return result.compactMap(\.self)
    }

    /// A silence this long between two segments ends a phrase; a change of
    /// speaker that nobody has marked yet usually sits in one.
    private static var phrasePauseSeconds: TimeInterval {
        CohereWordGrouping.pauseSplitSeconds
    }

    /// The indices of segments one phrase can run through: one after the other
    /// on the same track, whatever the other track has in between.
    private static func phraseRuns(in segments: [TimestampedSegment]) -> [[Int]] {
        var runs: [[Int]] = []
        var openRun: [String: Int] = [:]
        for (index, segment) in segments.enumerated() {
            if let run = openRun[segment.speaker], let last = runs[run].last.map({ segments[$0] }),
               last.suppressed == segment.suppressed, last.timesEstimated == segment.timesEstimated,
               segment.start - last.end < phrasePauseSeconds {
                runs[run].append(index)
            } else {
                openRun[segment.speaker] = runs.count
                runs.append([index])
            }
        }
        return runs
    }
}

private extension String {
    var isBlank: Bool {
        allSatisfy(\.isWhitespace)
    }
}
