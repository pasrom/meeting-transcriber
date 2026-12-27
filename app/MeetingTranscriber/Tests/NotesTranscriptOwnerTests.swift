@testable import Automation
@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline
@testable import ProtocolGen
@testable import SpeechProcessing
import XCTest

/// A picked transcript that a meeting in the queue is not done with. That
/// meeting writes its notes under the same name when it finishes, over the
/// ones the pick would have made.
@MainActor
final class NotesTranscriptOwnerTests: XCTestCase {
    private let engine = MockEngine()
    private let diarizer = MockDiarization()
    private let generator = MockProtocolGen()

    /// The whole chain on a real queue: the meeting parks for names, its
    /// transcript is picked, the names are confirmed. The notes of the pick
    /// were made and then overwritten.
    func testTheTranscriptOfAMeetingWaitingForNamesGetsOnlyTheMeetingsNotes() async throws {
        let (queue, job, transcript) = try await meetingWaitingForNames()
        var runs = 0
        generator.onGenerate = { runs += 1 }

        let outcome = queue.enqueueNotes(fromTranscripts: [transcript])
        await queue.awaitProcessing()

        XCTAssertEqual(outcome.inUse, [transcript])
        XCTAssertEqual(outcome.queued, [])
        XCTAssertEqual(outcome.skippedNotice?.body, """
        Still in use by a meeting in the queue: \(transcript.lastPathComponent). \
        Name its speakers, retry it or dismiss it in the menu first.
        """)
        XCTAssertFalse(FileManager.default.fileExists(atPath: Self.notes(of: transcript).path))

        try await confirmNames(of: job, in: queue)
        XCTAssertEqual(runs, 1, "notes were made twice for one meeting")
        XCTAssertTrue(try String(contentsOf: Self.notes(of: transcript), encoding: .utf8).contains("Speaker A: Hello"))
    }

    /// Between the draft and the end the transcript is the meeting's, in every
    /// state; `.waiting` is a meeting restored or retried after its draft.
    func testEveryUnfinishedStateHoldsTheTranscript() async throws {
        let (queue, job, transcript) = try await meetingWaitingForNames()
        for state in [JobState.waiting, .transcribing, .diarizing, .speakerNamingPending, .generatingProtocol] {
            let index = try XCTUnwrap(queue.jobs.firstIndex { $0.id == job })
            queue.jobs[index].state = state
            XCTAssertEqual(queue.enqueueNotes(fromTranscripts: [transcript]).inUse, [transcript], "\(state)")
        }
        XCTAssertEqual(queue.jobs.count, 1)
    }

    /// Retry runs the whole meeting again under the same names. A job that can
    /// no longer be retried writes nothing, so its transcript is free.
    func testAFailedMeetingHoldsItsTranscriptWhileItCanBeRetried() async throws {
        let (queue, job, transcript) = try await meetingWaitingForNames()
        queue.updateJobState(id: job, to: .error, error: "Failed")
        XCTAssertTrue(queue.canRetryJob(id: job), "test premise")
        XCTAssertEqual(queue.enqueueNotes(fromTranscripts: [transcript]).inUse, [transcript])

        let index = try XCTUnwrap(queue.jobs.firstIndex { $0.id == job })
        queue.jobs[index].recordRelocatedAudio(RelocatedAudioPaths(mix: nil, app: nil, mic: nil))
        XCTAssertFalse(queue.canRetryJob(id: job), "test premise")
        XCTAssertEqual(queue.enqueueNotes(fromTranscripts: [transcript]).queued.count, 1)
    }

    /// Dismissing is the way out the notice names.
    func testADismissedMeetingReleasesItsTranscript() async throws {
        let (queue, job, transcript) = try await meetingWaitingForNames()
        queue.removeJob(id: job)

        XCTAssertEqual(queue.enqueueNotes(fromTranscripts: [transcript]).queued.count, 1)
    }

    /// Finished without notes, still listed: the case the pick exists for.
    func testAFinishedMeetingReleasesItsTranscript() async throws {
        let (queue, job, transcript) = try await meetingWaitingForNames()
        generator.shouldThrow = true
        try await confirmNames(of: job, in: queue)
        XCTAssertEqual(queue.jobs.map(\.state), [.done], "test premise")
        generator.shouldThrow = false

        XCTAssertEqual(queue.enqueueNotes(fromTranscripts: [transcript]).queued.count, 1)
        await queue.awaitProcessing()
        XCTAssertTrue(FileManager.default.fileExists(atPath: Self.notes(of: transcript).path))
    }

    /// The same file by another path: through a linked folder, and in other
    /// letter case, which the usual macOS volume does not tell apart.
    func testTheTranscriptIsRecognisedByAnotherPath() async throws {
        let (queue, _, transcript) = try await meetingWaitingForNames()
        let link = try makeTempDirectory(prefix: "notes_owner_link").appendingPathComponent("linked")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: transcript.deletingLastPathComponent())
        let linked = link.appendingPathComponent(transcript.lastPathComponent)
        XCTAssertEqual(queue.enqueueNotes(fromTranscripts: [linked]).inUse, [linked])

        let upper = transcript.deletingLastPathComponent().appendingPathComponent(transcript.lastPathComponent.uppercased())
        let upperTxt = upper.deletingPathExtension().appendingPathExtension("txt")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: upperTxt.path), "case-sensitive volume")
        XCTAssertEqual(queue.enqueueNotes(fromTranscripts: [upperTxt]).inUse, [upperTxt])
    }

    /// Another meeting's transcript is not held up by the waiting one.
    func testAnotherTranscriptIsStillQueued() async throws {
        let (queue, _, transcript) = try await meetingWaitingForNames()
        let other = transcript.deletingLastPathComponent().appendingPathComponent("20261030_0900_standup.txt")
        try "[Me] Hello".write(to: other, atomically: true, encoding: .utf8)

        let outcome = queue.enqueueNotes(fromTranscripts: [transcript, other])

        XCTAssertEqual(outcome.inUse, [transcript])
        XCTAssertEqual(outcome.queued.count, 1)
    }

    #if !APPSTORE
        func testV1NamesTheTranscriptInUse() async throws {
            let (queue, _, transcript) = try await meetingWaitingForNames()
            var actions = MeetingNotesActions()
            actions.generate = { queue.enqueueNotes(fromTranscripts: $0, again: $1) }
            let server = DebugRPCServer(
                port: 0, token: "t", snapshot: { try RPCStateSnapshot.empty.jsonData() }, meetingNotes: actions,
            )

            let response = await server.route(HTTPRequest(
                method: "POST", path: "/v1/jobs/notes/generate",
                headers: ["authorization": "Bearer t"], body: Data(#"{"paths":["\#(transcript.path)"]}"#.utf8),
            ))

            XCTAssertEqual(response.status, 200)
            let body = try JSONDecoder().decode(NotesFromTranscriptResponse.self, from: response.body)
            XCTAssertEqual(body.inUse, [transcript.path])
            XCTAssertEqual(body.jobIDs, [])
        }
    #endif

    // MARK: - Fixtures

    /// A recording run through the real queue until it waits for names.
    private func meetingWaitingForNames() async throws -> (queue: PipelineQueue, job: UUID, transcript: URL) {
        let dir = try makeTempDirectory(prefix: "notes_owner")
        engine.segmentsToReturn = [TimestampedSegment(start: 0, end: 5, text: "Hello")]
        diarizer.resultToReturn = DiarizationResult(
            segments: [.init(start: 0, end: 5, speaker: "SPEAKER_0")],
            speakingTimes: ["SPEAKER_0": 5], autoNames: [:], embeddings: ["SPEAKER_0": [1, 0, 0]],
        )
        let queue = PipelineQueue(
            engine: engine, diarizationFactory: { [diarizer] in diarizer },
            protocolGeneratorFactory: { [generator] in generator },
            outputDir: dir, logDir: dir, stagingDir: dir.appendingPathComponent("staging"),
            diarizeEnabled: true, inFlightRuns: InFlightRunRegistry(),
        )
        let job = try PipelineJob(
            meetingTitle: "Standup", appName: "Teams", mixPath: createTestAudioFile(in: dir),
            appPath: nil, micPath: nil, micDelay: 0,
        )
        queue.enqueue(job)
        await queue.awaitProcessing()
        XCTAssertEqual(queue.jobs.first?.state, .speakerNamingPending, "test premise")
        return try (queue, job.id, XCTUnwrap(queue.jobs.first?.transcriptPath))
    }

    private func confirmNames(of job: UUID, in queue: PipelineQueue) async throws {
        XCTAssertNil(queue.completeSpeakerNaming(jobID: job, result: .confirmed(["SPEAKER_0": "Speaker A"])))
        for task in try XCTUnwrap(queue.naming.lateWork[job]?.values) {
            await task.value
        }
    }

    private static func notes(of transcript: URL) -> URL {
        transcript.deletingPathExtension().appendingPathExtension("md")
    }
}
