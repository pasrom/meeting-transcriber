import AudioTapLib
import Foundation

/// A transcribed segment with timestamps and optional speaker label.
///
/// Every field is `var` on purpose: downstream passes (delay shift, VAD
/// remap, block merge) adjust one or two fields on an existing value, and
/// copy-and-mutate is what keeps the fields they do NOT touch. A memberwise
/// rebuild instead silently resets whatever it forgot to pass — that is how
/// the delay shift once dropped `suppressed` and reintroduced the very
/// duplicates it marks (issue #581).
package struct TimestampedSegment: Codable {
    var start: TimeInterval // seconds
    package internal(set) var end: TimeInterval // seconds
    var text: String
    var speaker: String = ""
    /// Set when this microphone segment is the loudspeaker output coming back
    /// through the microphone, i.e. a second copy of something the app track
    /// already carries. Left in place rather than deleted: the words are still
    /// recoverable from the stored segments, and diarization still sees the
    /// timing. Only the rendered transcript leaves them out.
    package internal(set) var suppressed: Bool = false
    /// Set when the times are not measured, or not for all of the text: Cohere
    /// spreads text without word times over the stretch it was spoken in by
    /// length, and lets a few untimed words ride on the time of the word
    /// before them. Such a segment says nothing exact about when its words
    /// were spoken, so the mute filter and the echo classifier do not judge
    /// it by its time.
    var timesEstimated: Bool = false
    /// Between which moments the words were spoken, where the engine knows that
    /// better than the exact times (`WordTimedSegmentSeeker`). Only the mute filter
    /// asks, before anything joins or stores segments, so it is not stored.
    var heardWithin: ClosedRange<TimeInterval>?
    /// The diarization label the speaker was assigned by, as the naming window
    /// keys it (`R_` / `M_` on two tracks). Nil on a line that has none: before
    /// diarization, and on the side whose track was not diarized, which carries
    /// "Remote" or the microphone's name. Unlike `speaker`, which two voices can
    /// share, this says whose line it is.
    var voice: String?

    private enum CodingKeys: String, CodingKey {
        case start, end, text, speaker, suppressed, timesEstimated, voice
    }

    /// Spelled out because a synthesized decoder requires every key, defaults or
    /// not. `suppressed` and `timesEstimated` are new on a shape that is already persisted in speaker
    /// naming data, and a throwing decode there would discard the whole file and
    /// with it a job's pending naming.
    init(
        start: TimeInterval, end: TimeInterval, text: String, speaker: String = "", suppressed: Bool = false,
        timesEstimated: Bool = false,
    ) {
        self.start = start
        self.end = end
        self.text = text
        self.speaker = speaker
        self.suppressed = suppressed
        self.timesEstimated = timesEstimated
    }

    package init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        start = try container.decode(TimeInterval.self, forKey: .start)
        end = try container.decode(TimeInterval.self, forKey: .end)
        text = try container.decode(String.self, forKey: .text)
        speaker = try container.decodeIfPresent(String.self, forKey: .speaker) ?? ""
        suppressed = try container.decodeIfPresent(Bool.self, forKey: .suppressed) ?? false
        timesEstimated = try container.decodeIfPresent(Bool.self, forKey: .timesEstimated) ?? false
        voice = try container.decodeIfPresent(String.self, forKey: .voice)
    }
}

package extension [TimestampedSegment] {
    /// The transcript as written to disk, without the segments that are only the
    /// loudspeaker coming back, and under the recording-level note when there is
    /// one. One helper rather than a filter at each of the three rendering
    /// sites, so a fourth cannot quietly reintroduce the duplicates. The note
    /// rides here for that same reason, and `note` has no default so a site
    /// with nothing to add says `nil` rather than forgets: applying it at each
    /// *write* site instead missed the mid-pipeline draft. Mute markers ride
    /// here for the same reason, placed by time among the lines.
    func transcriptText(note: String?, micMuted: [MicMuteInterval]) -> String {
        let spoken = filter { !$0.suppressed }.map { (start: $0.start, line: $0.formattedLine) }
        let markers = micMuted.map { (start: $0.start, line: $0.transcriptMarker) }
        // Markers first, so one sorts ahead of a line starting at the same moment.
        let lines = (markers + spoken).enumerated()
            .sorted { ($0.element.start, $0.offset) < ($1.element.start, $1.offset) }
            .map(\.element.line)
        return TranscriptNote.prepend(note, to: lines.joined(separator: "\n"))
    }

    /// Whether `transcriptText` writes a speaker into any of its lines.
    var hasSpeakerLabels: Bool {
        contains { !$0.suppressed && !$0.speaker.isEmpty }
    }
}

extension TimestampedSegment {
    /// A silence this long between two words ends a segment even without
    /// punctuation, and a phrase the spelling rules look for: the other side may
    /// have spoken in it, or somebody else goes on after it. A segment that
    /// spans one is sorted before what was said in it. One value for both, or a
    /// cut made at a pause would be joined again.
    static let pauseSplitSeconds: TimeInterval = 1.0

    /// A copy moved by `offset` seconds. The one sanctioned way to put a
    /// segment on a different timeline: it touches nothing but the two
    /// timestamps, so a field added to the type later travels along instead
    /// of resetting to its default.
    func shifted(by offset: TimeInterval) -> TimestampedSegment {
        var copy = self
        copy.start += offset
        copy.end += offset
        copy.heardWithin = heardWithin.map { $0.lowerBound + offset ... $0.upperBound + offset }
        return copy
    }

    /// Format timestamp as [MM:SS] or [H:MM:SS] for long recordings.
    var formattedTimestamp: String {
        "[\(Self.clockTime(start))]"
    }

    static func clockTime(_ time: TimeInterval) -> String {
        let total = Int(time)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0
            ? String(format: "%d:%02d:%02d", h, m, s)
            : String(format: "%02d:%02d", m, s)
    }

    /// Format as "[MM:SS] Speaker: text" or "[MM:SS] text" if no speaker.
    var formattedLine: String {
        let ts = formattedTimestamp
        if speaker.isEmpty {
            return "\(ts) \(text)"
        }
        return "\(ts) \(speaker): \(text)"
    }
}

extension MicMuteInterval {
    /// Past any real recording, and small enough that its frame count at any
    /// sample rate, and its clock time, convert to `Int` without trapping.
    static let maxSeconds: TimeInterval = 7 * 24 * 3600

    /// Bracketed like the recording note, so it cannot read as something said.
    var transcriptMarker: String {
        "[Mic muted \(TimestampedSegment.clockTime(start))–\(TimestampedSegment.clockTime(end))]"
    }
}

package extension [MicMuteInterval] {
    func shifted(by offset: TimeInterval) -> [MicMuteInterval] {
        map { MicMuteInterval(start: $0.start + offset, end: $0.end + offset) }
    }

    /// Finite, within `[0, MicMuteInterval.maxSeconds]`, ordered and merged where
    /// they overlap. They come from files on disk, a reimported sidecar among
    /// them, and the frame arithmetic traps on a huge value or double-counts
    /// an overlap into a recording "muted throughout".
    var sanitized: [MicMuteInterval] {
        let clipped = compactMap { interval -> MicMuteInterval? in
            guard interval.start.isFinite, interval.end.isFinite else { return nil }

            let start = Swift.max(0, interval.start)
            let end = Swift.min(interval.end, MicMuteInterval.maxSeconds)
            return end > start ? MicMuteInterval(start: start, end: end) : nil
        }
        var merged: [MicMuteInterval] = []
        for interval in clipped.sorted(by: { $0.start < $1.start }) {
            if let last = merged.last, interval.start <= last.end {
                merged[merged.count - 1] = MicMuteInterval(start: last.start, end: Swift.max(last.end, interval.end))
            } else {
                merged.append(interval)
            }
        }
        return merged
    }

    func mutedFrames(rate: Int) -> Int {
        var seconds: TimeInterval = 0
        for interval in self {
            seconds += interval.end - interval.start
        }
        return Int(seconds * Double(rate))
    }
}

extension TimestampedSegment {
    /// The share of a segment that may lie inside mutes before it is dropped.
    /// Not zero, because a sentence that ended as the user muted still holds words
    /// that were recorded; not near one, because the engines invent text on long
    /// zeroes and that text would survive. So a long segment that runs from real
    /// speech into a mute is dropped whole, and one just under half invented is kept.
    static let maxMutedShare = 0.5

    /// Seconds. Less than this left outside the mutes is a rounding error or a sliver
    /// with room for no word. It is more than a `Float`'s error in half a day of audio, and
    /// half of the least that is left of a segment of one step of Whisper's
    /// (0.02 s) when half of it is muted.
    static let leastUnmuted: TimeInterval = 0.005
}

package extension [TimestampedSegment] {
    /// Drops text timed mostly inside a muted stretch. A segment that says between
    /// which moments its words lie (`heardWithin`) is judged by that alone: it goes
    /// once less than `leastUnmuted` of it is outside the mutes, or less than all of
    /// it if it is shorter than that. Of the others, one without a length is always
    /// kept, even wholly inside a mute: it has no share to measure. So is one whose
    /// times are estimated (`timesEstimated`): they say nothing about when the words
    /// were spoken.
    func removingMuted(_ intervals: [MicMuteInterval]) -> [TimestampedSegment] {
        guard !intervals.isEmpty else { return self }

        func muted(_ start: TimeInterval, _ end: TimeInterval) -> TimeInterval {
            intervals.reduce(0) { $0 + Swift.max(0, Swift.min(end, $1.end) - Swift.max(start, $1.start)) }
        }
        return filter { segment in
            if let span = segment.heardWithin {
                let length = span.upperBound - span.lowerBound
                return length - muted(span.lowerBound, span.upperBound) >= Swift.min(length, TimestampedSegment.leastUnmuted)
            }
            return segment.timesEstimated
                || muted(segment.start, segment.end) <= TimestampedSegment.maxMutedShare * (segment.end - segment.start)
        }
    }
}

/// Leaving whole voices out of a transcript, by the label each segment was
/// given (`TimestampedSegment.voice`), never by the name its line shows: names
/// collide, and lines under one name are merged when they are rendered.
package extension [TimestampedSegment] {
    /// Without the segments of `voices`, and with `names` (label to name) on
    /// the rest. A label without a name there keeps the speaker it shows.
    func leavingOut(_ voices: Set<String>, naming names: [String: String]) -> Self {
        filter { segment in segment.voice.map { !voices.contains($0) } ?? true }
            .map { segment in
                guard let voice = segment.voice, let name = names[voice], !name.isEmpty else { return segment }
                var named = segment
                named.speaker = name
                return named
            }
    }

    /// What each voice says, by label: one text per stretch in which no other
    /// voice speaks. Not the lines of the transcript, where stretches of two
    /// voices under one name are one.
    func passagesByVoice() -> [String: [String]] {
        let byVoice = map { segment in
            var copy = segment
            copy.speaker = segment.voice ?? ""
            return copy
        }
        return DiarizationProcess.mergeConsecutiveSpeakers(byVoice).reduce(into: [:]) { passages, segment in
            if let voice = segment.voice { passages[voice, default: []].append(segment.text) }
        }
    }

    /// What was said, in order of time, without the segments that are only the
    /// loudspeaker coming back. By the voice and not by the speaker, which can be
    /// a recognised name.
    var spokenLines: [(voice: String?, start: TimeInterval, end: TimeInterval, timesEstimated: Bool, text: String)] { // swiftlint:disable:this large_tuple
        filter { !$0.suppressed }.sorted { $0.start < $1.start }
            .map { ($0.voice, $0.start, $0.end, $0.timesEstimated, $0.text) }
    }

    var holdsSpokenText: Bool {
        contains { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }
}
