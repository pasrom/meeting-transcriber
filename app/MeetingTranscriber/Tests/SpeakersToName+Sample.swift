#if !APPSTORE
    import Core
    import Foundation
    @testable import Pipeline
    @testable import SpeechProcessing

    extension SpeakersToName {
        /// As in `docs/hooks/names.requested.json`. Other voices get one turn each,
        /// and the words are those of `spoken`, by voice.
        static func sample(
            // swiftlint:disable:next discouraged_optional_collection
            voices: [String] = ["M_S1", "R_S1"], spoken: [String?]? = ["R_S1", "M_S1"], jobID: UUID = UUID(),
        ) throws -> Self {
            func date(_ time: String) throws -> Date {
                try Date("2026-01-15T10:\(time)Z", strategy: .iso8601.year().month().day().time(includingFractionalSeconds: true))
            }
            let start = try date("00:10.000")
            let job = try PipelineJob(
                meetingTitle: "Weekly planning", appName: "Microsoft Teams", mixPath: nil, appPath: nil, micPath: nil, micDelay: 0,
                titleOrigin: .meeting,
                capture: CaptureWindow(startedAt: date("00:03.112"), endedAt: date("46:02.871"), timelineStartedAt: start),
            )
            var data = PipelineQueue.SpeakerNamingData(
                jobID: jobID, meetingTitle: "Weekly planning", mapping: Dictionary(uniqueKeysWithValues: voices.map { ($0, $0) }),
                speakingTimes: [:], embeddings: [:], audioPath: nil,
                segments: voices.map { $0.hasPrefix("M_") ? .init(start: 5.42, end: 9.05, speaker: $0) : .init(start: 0.24, end: 2.9, speaker: $0) },
                participants: [], isDualSource: true,
            )
            if let spoken {
                data.transcript = .init(segments: spoken.map { voice in
                    var segment = voice == "M_S1"
                        ? TimestampedSegment(start: 5.5, end: 9, text: "Yes, Thursday works for me.")
                        : TimestampedSegment(start: 0.3, end: 2.8, text: "Can we move the maintenance window?")
                    segment.voice = voice
                    return segment
                })
            }
            guard let speakers = Self(job: job, data: data) else { throw CocoaError(.featureUnsupported) }
            return speakers
        }
    }
#endif
