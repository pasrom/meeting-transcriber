#if !APPSTORE
    @testable import Automation
    @testable import Pipeline
    @testable import SpeechProcessing
    import XCTest

    /// What a job says about the voices it needs names for.
    final class SpeakersToNameTests: XCTestCase {
        private let start = Date(timeIntervalSince1970: 1_777_000_000)

        private func job(timeline: TimeInterval? = 4) -> PipelineJob {
            PipelineJob(
                meetingTitle: "Standup", appName: "Teams", mixPath: nil, appPath: nil, micPath: nil, micDelay: 0,
                capture: CaptureWindow(
                    startedAt: start, endedAt: start.addingTimeInterval(60),
                    timelineStartedAt: timeline.map(start.addingTimeInterval),
                ),
            )
        }

        private func data(_ job: PipelineJob, _ mapping: [String: String]) -> PipelineQueue.SpeakerNamingData {
            .init(
                jobID: job.id, meetingTitle: "Standup", mapping: mapping, speakingTimes: [:], embeddings: [:], audioPath: nil,
                segments: [
                    .init(start: 10, end: 11, speaker: "R_S1"), .init(start: 3, end: 5, speaker: "M_S1"), .init(start: 1, end: 2, speaker: "R_S1"),
                ],
                participants: ["Kim"], isDualSource: true,
            )
        }

        /// What a hook gets of it: `naming` as it is in the line.
        private func sent(_ job: PipelineJob, _ data: PipelineQueue.SpeakerNamingData) throws -> String {
            let line = try HookNamesQuestion(XCTUnwrap(SpeakersToName(job: job, data: data))).line()
            return try XCTUnwrap(String(bytes: line, encoding: .utf8)?.firstMatch(of: /"naming":(.*),"occurred_at"/)?.output.1).description
        }

        /// The tracks begin at 03:06:44, four seconds after the recording.
        private func times(_ from: Int, _ to: Int) -> (start: String, end: String) {
            ("\"started_at\":\"2026-04-24T03:06:\(44 + from).000Z\"", "\"ended_at\":\"2026-04-24T03:06:\(44 + to).000Z\"")
        }

        func testTheTimesCountFromTheStartOfTheTracks() throws {
            let job = job()
            func turn(_ from: Int, _ to: Int) -> String {
                "{\(times(from, to).end),\(times(from, to).start)}"
            }
            let speakers = [
                #"{"label":"M_S1","track":"mic","turns":[\#(turn(3, 5))]}"#,
                #"{"label":"R_S1","track":"app","turns":[\#(turn(1, 2)),\#(turn(10, 11))]}"#,
                #"{"label":"S3","track":null,"turns":[]}"#,
            ].joined(separator: ",")
            XCTAssertEqual(
                try sent(job, data(job, ["R_S1": "Alex", "M_S1": "M_S1", "S3": "S3"])),
                #"{"app_name":"Teams","segments":null,"speakers":[\#(speakers)]}"#,
            )
        }

        /// Neither a recognised name nor the echo of the others.
        func testTheWordsGoByTheVoice() throws {
            let job = job()
            var data = data(job, ["R_S1": "Alex"])
            var (late, echo, early) = (
                TimestampedSegment(start: 9, end: 10, text: "Later.", speaker: "Alex", timesEstimated: true),
                TimestampedSegment(start: 5, end: 6, text: "Hello.", speaker: "Me", suppressed: true),
                TimestampedSegment(start: 1, end: 2, text: "Hello.", speaker: "Remote"),
            )
            (late.voice, echo.voice, early.voice) = ("R_S1", "M_S1", nil)
            data.transcript = .init(segments: [late, echo, early])

            let (first, second) = (times(1, 2), times(9, 10))
            let segments = [
                #"{\#(first.end),"label":null,\#(first.start),"text":"Hello.","time_estimated":false}"#,
                #"{\#(second.end),"label":"R_S1",\#(second.start),"text":"Later.","time_estimated":true}"#,
            ].joined(separator: ",")
            let sent = try sent(job, data)
            XCTAssertTrue(sent.hasPrefix(#"{"app_name":"Teams","segments":[\#(segments)],"speakers""#), sent)
        }

        func testWithoutATimeOfDayOrAVoiceThereIsNothingToAsk() {
            let (known, unknown) = (job(), job(timeline: nil))
            XCTAssertNil(SpeakersToName(job: unknown, data: data(unknown, ["R_S1": "R_S1"])))
            XCTAssertNil(SpeakersToName(job: known, data: data(known, [:])))
            XCTAssertNotNil(SpeakersToName(job: known, data: data(known, ["R_S1": "R_S1"])), "test premise")
        }
    }
#endif
