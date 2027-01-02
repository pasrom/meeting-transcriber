import Core
import Foundation
import SpeechProcessing

// The speaker-naming value types live in their own file (split out of
// `PipelineQueue.swift`), but stay nested under `PipelineQueue` so the many
// existing references (`PipelineQueue.SpeakerNamingData`, its `.Segment`, and
// `PipelineQueue.SpeakerNamingResult`) across the UI, RPC, persistence, and
// tests keep resolving unchanged. The Codable wire format is namespace-
// independent (no type name is encoded), so the move is purely organisational.
package extension PipelineQueue {
    /// Data for the speaker naming popup.
    struct SpeakerNamingData: Codable {
        package let jobID: UUID
        package let meetingTitle: String
        package let mapping: [String: String] // label → auto-matched name or label
        package let speakingTimes: [String: TimeInterval]
        let embeddings: [String: [Float]]
        package private(set) var audioPath: URL? // 16kHz mix; the sample's fallback (`sampleSources`)
        package let segments: [Segment] // for extracting speaker snippets
        package let participants: [String] // Teams participant names as suggestions
        package let isDualSource: Bool
        /// The separate app and microphone tracks of a dual-source recording,
        /// so a speaker's sample can be played from their own track rather
        /// than the mix. Nil for single-source recordings and for naming data
        /// saved before this existed; playback then uses `audioPath`.
        var tracks: TrackAudio?
        /// What the saved transcript was rendered from, each segment with the
        /// label it was given, so that a voice can be left out of it. Nil in
        /// naming data saved before this existed, for a voice enrollment, and
        /// when it could not be stored: no voice can be left out then.
        package internal(set) var transcript: TranscriptSource?
        /// Per-instance identity for SwiftUI `.onChange` change-detection.
        /// Late re-diarization can produce a `mapping`/`speakingTimes` set
        /// that compares byte-equal to the previous run (same speaker count,
        /// same matcher output) — without a fresh marker, the naming view's
        /// per-presentation reset never fires and consecutive Re-run clicks
        /// are silently swallowed by the dialog's answer gate (`NamingAnswerGate`). Excluded
        /// from CodingKeys so disk reloads regenerate it.
        package internal(set) var revision: UUID = .init()

        package init(
            jobID: UUID,
            meetingTitle: String,
            mapping: [String: String],
            speakingTimes: [String: TimeInterval],
            embeddings: [String: [Float]],
            audioPath: URL?,
            segments: [Segment],
            participants: [String],
            isDualSource: Bool,
            tracks: TrackAudio? = nil,
            revision: UUID = .init(),
        ) {
            self.jobID = jobID
            self.meetingTitle = meetingTitle
            self.mapping = mapping
            self.speakingTimes = speakingTimes
            self.embeddings = embeddings
            self.audioPath = audioPath
            self.segments = segments
            self.participants = participants
            self.isDualSource = isDualSource
            self.tracks = tracks
            self.revision = revision
        }

        private enum CodingKeys: String, CodingKey {
            case jobID, meetingTitle, mapping, speakingTimes, embeddings,
                 audioPath, segments, participants, isDualSource, tracks, transcript
        }

        /// The segments behind one saved transcript. The ID ties an answer to
        /// them: after a re-run the same label can be somebody else's.
        package struct TranscriptSource: Codable {
            package let id: UUID
            package let segments: [TimestampedSegment]

            init(segments: [TimestampedSegment]) {
                id = UUID()
                self.segments = segments
            }
        }

        /// Where each track of a dual-source recording lies. `micDelay` is
        /// the offset the pipeline shifts the microphone's segments by onto
        /// the app (and mix) timeline, so a microphone sample is cut at the
        /// segment's time minus it.
        package struct TrackAudio: Codable, Equatable {
            let app: URL
            let mic: URL
            let micDelay: TimeInterval

            /// The per-track files a dual-source job keeps in its recordings
            /// folder (same slug as the mix) for late re-diarization, named
            /// as `SpeakerNamingStore` names them. They live as long as the
            /// naming data does. Nil without the job's microphone delay, which
            /// the cut of a microphone sample needs.
            static func persisted(inRecordings recordings: URL, slug: String, micDelay: TimeInterval?) -> Self? {
                guard let micDelay else { return nil }
                return Self(
                    app: recordings.appendingPathComponent("\(slug)\(SpeakerNamingStore.appTrackSuffix)"),
                    mic: recordings.appendingPathComponent("\(slug)\(SpeakerNamingStore.micTrackSuffix)"),
                    micDelay: micDelay,
                )
            }
        }

        /// The same data with its audio in the first of `folders` that has the
        /// mix, for a copy whose own is gone: the run went on in another folder
        /// and the copy could not follow. Its files keep their names.
        func withAudio(foundIn folders: [URL]) -> Self {
            let fm = FileManager.default
            guard let audioPath, !fm.fileExists(atPath: audioPath.path) else { return self }
            let folder = folders.first { fm.fileExists(atPath: $0.appendingPathComponent(audioPath.lastPathComponent).path) }
            return folder.map(withAudio(inRecordings:)) ?? self
        }

        /// The same data with its audio files in another recordings folder,
        /// under the names they have.
        func withAudio(inRecordings recordings: URL) -> Self {
            func moved(_ file: URL) -> URL {
                recordings.appendingPathComponent(file.lastPathComponent)
            }
            var data = self
            data.audioPath = audioPath.map(moved)
            data.tracks = tracks.map { TrackAudio(app: moved($0.app), mic: moved($0.mic), micDelay: $0.micDelay) }
            return data
        }

        /// A file and the span of it that holds a speaker's sample.
        package struct SampleSource: Equatable, Sendable {
            package let url: URL
            package let start: TimeInterval
            package let end: TimeInterval
        }

        /// The files and spans to try for `segment`'s sample, best first: the
        /// speaker's own track for an `R_` (app) or `M_` (microphone) label
        /// when the tracks are known, then the mix. The mix carries both sides
        /// at once, and mixing also lowers the microphone while the app track
        /// is loud (`AudioMixer.suppressEcho`), so a local speaker's sample
        /// from it was quiet and choppy and had the far end over it. An
        /// unprefixed label (single-source, or a dual-source job whose one
        /// track failed) has no track to choose. The mix stays in the list so
        /// that a track file that is missing, unreadable or shorter than the
        /// span still plays what it played before.
        package func sampleSources(for segment: Segment) -> [SampleSource] {
            var sources: [SampleSource] = []
            if let tracks {
                switch SpeakerKey(encoded: segment.speaker).track {
                case .app:
                    sources.append(SampleSource(url: tracks.app, start: segment.start, end: segment.end))

                case .mic:
                    sources.append(SampleSource(
                        url: tracks.mic, start: segment.start - tracks.micDelay, end: segment.end - tracks.micDelay,
                    ))

                case .single:
                    break
                }
            }
            if let audioPath {
                sources.append(SampleSource(url: audioPath, start: segment.start, end: segment.end))
            }
            return sources
        }

        package struct Segment: Codable {
            package let start: TimeInterval
            package let end: TimeInterval
            package let speaker: String

            package init(start: TimeInterval, end: TimeInterval, speaker: String) {
                self.start = start
                self.end = end
                self.speaker = speaker
            }
        }
    }

    /// Result from the speaker naming popup.
    enum SpeakerNamingResult {
        case confirmed([String: String]) // user confirmed with mapping
        case rerun(SpeakerCountRange) // re-run diarization with these speaker bounds (current mode)
        /// Re-run diarization with a different mode AND speaker bounds. New in
        /// the Mode↔Count-coupling follow-up: lets the user recover from a
        /// wrong-mode-at-recording-time (e.g. Sortformer's 4-speaker cap hit
        /// on a 6-speaker meeting) without leaving the naming dialog.
        case rerunWithMode(DiarizerMode, SpeakerCountRange)
        /// Confirmed with voices that are not part of the meeting.
        case leavingOut(LeaveOutAnswer)
        case skipped // user skipped
    }
}
