import os
@testable import Pipeline
@testable import ProtocolGen
@testable import SpeechProcessing
import XCTest

/// The app ends at some point between the confirm that leaves a voice out and
/// the finished meeting. The next launch finishes that answer, and the voice
/// comes back in none of the cases.
@MainActor
final class LeaveVoiceOutRestartTests: XCTestCase {
    // swiftlint:disable:previous balanced_xctest_lifecycle
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var meeting: LeaveVoiceOutFixture!

    private let radio = LeaveVoiceOutFixture.radio
    private let names = ["SPEAKER_0": "Dana"]
    private let expected = "[00:00] Dana: Hello all\n[00:10] Dana: Let us start\n[00:15] SPEAKER_1: Fine with me"

    override func setUp() async throws {
        try await super.setUp()
        meeting = try LeaveVoiceOutFixture(root: makeTempDirectory(prefix: "leave-voice-out-restart"))
    }

    /// Copies everything on disk before and after each write of the job list,
    /// which is what an app that ends there leaves behind.
    private final class DiskStates: Sendable {
        private let root: URL
        private let copies: URL
        private let taken = OSAllocatedUnfairLock(initialState: [URL]())
        private let isOn = Flag()

        init(of root: URL, in copies: URL) {
            self.root = root
            self.copies = copies
        }

        var all: [URL] {
            taken.withLock(\.self)
        }

        func start() {
            isOn.set()
        }

        func write(_ jobs: [PipelineJob], to url: URL) throws {
            copy()
            try PipelineSnapshot.save(jobs, to: url)
            copy()
        }

        private func copy() {
            guard isOn.isSet else { return }
            let target = copies.appendingPathComponent("\(taken.withLock(\.count))")
            // One by one: a file the app replaces meanwhile would end a copy of
            // the whole folder halfway.
            let fm = FileManager.default
            for path in (try? fm.subpathsOfDirectory(atPath: root.path)) ?? [] {
                let source = root.appendingPathComponent(path)
                let copy = target.appendingPathComponent(path)
                try? fm.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
                var isFolder: ObjCBool = false
                if fm.fileExists(atPath: source.path, isDirectory: &isFolder), !isFolder.boolValue {
                    try? fm.copyItem(at: source, to: copy)
                }
            }
            taken.withLock { $0.append(target) }
        }
    }

    func testEveryPointOfTheWayEndsWithoutTheVoice() async throws {
        let states = try DiskStates(of: meeting.root, in: makeTempDirectory(prefix: "leave-voice-out-states"))
        let queue = meeting.makeQueue { try states.write($0, to: $1) }
        let job = try await meeting.waitingJob(in: queue)
        await queue.awaitSnapshotFlush()
        states.start()
        try queue.completeSpeakerNaming(
            jobID: job.id, result: meeting.answer(leavingOut: [radio], of: job, in: queue, names: names),
        )
        await waitFor(queue.jobs.first?.state == .done)
        await queue.awaitSnapshotFlush()
        queue.retire()

        var answered = 0
        var seen: Set<String> = []
        for (index, state) in states.all.enumerated() {
            try FileManager.default.removeItem(at: meeting.root)
            try FileManager.default.copyItem(at: state, to: meeting.root)
            let saved = try XCTUnwrap(PipelineSnapshot.load(from: meeting.log)?.first, "state \(index)")
            let isWritten = try meeting.transcript(of: saved) == expected
            seen.insert("\(saved.state) answer=\(saved.leaveOutAnswer != nil) written=\(isWritten) applied=\(saved.voicesLeftOut == true)")
            let learned = meeting.speakers.loadDB().map(\.useCount)
            meeting.generator.capturedTranscript = nil
            let relaunched = meeting.makeQueue()
            relaunched.loadSnapshot()
            if saved.state == .speakerNamingPending {
                // Ended before the answer was on disk: nothing was changed, and it asks again.
                XCTAssertFalse(isWritten, "state \(index)")
                XCTAssertEqual(relaunched.pendingSpeakerNamingJobs.map(\.id), [job.id], "state \(index)")
                await relaunched.awaitSnapshotFlush()
                relaunched.retire()
                continue
            }
            answered += 1
            await relaunched.awaitProcessing()
            await waitFor(relaunched.jobs.allSatisfy { $0.state == .done })
            await relaunched.awaitSnapshotFlush()

            XCTAssertEqual(try meeting.transcript(of: saved), expected, "state \(index)")
            XCTAssertEqual(meeting.filesWithRadio(), [], "state \(index)")
            if saved.state != .done, saved.protocolPath == nil {
                XCTAssertEqual(meeting.generator.capturedTranscript, expected, "state \(index)")
            } else {
                XCTAssertNil(meeting.generator.capturedTranscript, "state \(index): the notes are there")
            }
            if saved.leaveOutAnswer != nil {
                XCTAssertEqual(learned, [], "state \(index): learned before the voices are known to be out")
                XCTAssertEqual(meeting.speakers.loadDB().map(\.name), ["Dana"], "state \(index)")
                XCTAssertEqual(meeting.speakers.loadDB().map(\.useCount), [1], "state \(index)")
            } else {
                XCTAssertEqual(meeting.speakers.loadDB().map(\.useCount), learned, "state \(index): learned twice")
            }
            XCTAssertEqual(meeting.diarization.runCount, 1, "state \(index): made again from the recording")
            relaunched.retire()
        }
        XCTAssertGreaterThan(answered, 3, "test premise: \(seen)")
        // The steps that differ in what the next launch has to do.
        for step in [
            "generatingProtocol answer=true written=false applied=false",
            "generatingProtocol answer=true written=true applied=false",
            "generatingProtocol answer=false written=true applied=true",
        ] { XCTAssertTrue(seen.contains(step), "\(step) is not among \(seen)") }
    }

    /// The saved state a test edits before the next launch: an answer on disk
    /// and nothing done for it yet.
    private func answeredMeeting(
        _ change: (inout PipelineJob) throws -> Void = { _ in },
    ) async throws -> PipelineJob {
        let queue = meeting.makeQueue()
        let waiting = try await meeting.waitingJob(in: queue)
        await queue.awaitSnapshotFlush()
        let data = try XCTUnwrap(queue.naming.speakerNamingDataByJob[waiting.id])
        queue.retire()
        var job = waiting
        job.state = .generatingProtocol
        job.leaveOutAnswer = LeaveOutAnswer(leavingOut: [radio], names: names, of: data)
        try change(&job)
        try PipelineSnapshot.save([job], to: meeting.log)
        return job
    }

    /// Nothing is there to take the voice out with, or the file is not the one
    /// the answer was given to. No new run from the audio, which would bring
    /// every voice back, and Retry goes on once the cause is gone.
    func testWithoutWhatItNeedsTheAnswerEndsInAnErrorUntilItIsBack() async throws {
        for (problem, failure) in [
            ("data", LeaveOutFailure.namingDataUnreadable), ("gone", .transcriptUnreadable), ("edited", .transcriptChanged),
        ] {
            meeting = try LeaveVoiceOutFixture(root: makeTempDirectory(prefix: "leave-voice-out-\(problem)"))
            // One of them from an upload, which has no recording to run again.
            let job = try await answeredMeeting { $0.uploadID = problem == "data" ? "upload" : nil }
            let transcript = try XCTUnwrap(job.transcriptPath)
            let recordings = meeting.output.appendingPathComponent("recordings", isDirectory: true)
            let file = try problem == "data"
                ? recordings.appendingPathComponent(XCTUnwrap(job.namingSlug) + SpeakerNamingStore.namingJSONSuffix)
                : transcript
            let before = try Data(contentsOf: file)
            try FileManager.default.removeItem(at: file)
            if problem == "edited" { try Data("edited".utf8).write(to: file) }
            let relaunched = meeting.makeQueue()

            relaunched.loadSnapshot()
            await waitFor(relaunched.jobs.first?.state == .error)
            XCTAssertEqual(relaunched.jobs.first?.error, failure.rawValue, problem)
            XCTAssertNotNil(relaunched.jobs.first?.leaveOutAnswer, problem)
            XCTAssertTrue(relaunched.retryJob(id: job.id), problem)
            XCTAssertNil(relaunched.jobs.first?.error, problem)
            await waitFor(relaunched.jobs.first?.state == .error)
            XCTAssertEqual(relaunched.jobs.first?.error, failure.rawValue, problem)
            XCTAssertFalse(meeting.generator.generateCalled, problem)
            if problem == "edited" { XCTAssertEqual(try meeting.transcript(of: job), "edited") }

            try before.write(to: file)
            XCTAssertTrue(relaunched.retryJob(id: job.id), problem)
            await waitFor(relaunched.jobs.first?.state == .done)
            XCTAssertEqual(try meeting.transcript(of: job), expected, problem)
            XCTAssertEqual(meeting.diarization.runCount, 1, problem)
        }
    }

    /// The voices are out and only the notes are missing. Naming data that
    /// could not be deleted must not read as a transcript that was never
    /// written, nor a launch that ended before its turn came.
    func testOnceWrittenTheMeetingIsNeverRunAgainFromItsAudio() async throws {
        for state in [JobState.generatingProtocol, .waiting] {
            meeting = try LeaveVoiceOutFixture(root: makeTempDirectory(prefix: "leave-voice-out-\(state)"))
            let job = try await answeredMeeting { job in
                job.state = state
                job.leaveOutAnswer = nil
                job.voicesLeftOut = true
            }
            try expected.write(to: XCTUnwrap(job.transcriptPath), atomically: true, encoding: .utf8)
            let relaunched = meeting.makeQueue()

            relaunched.loadSnapshot()
            await relaunched.awaitProcessing()

            XCTAssertEqual(relaunched.jobs.first?.state, .done, "\(state)")
            XCTAssertEqual(meeting.generator.capturedTranscript, expected, "\(state)")
            XCTAssertEqual(meeting.diarization.runCount, 1, "\(state)")
        }
    }

    /// A launch that ended before its turn came put the job back to waiting.
    func testNotesThatAreAlreadyThereAreNotMadeAgain() async throws {
        let notes = meeting.output.appendingPathComponent("sync.md")
        try "notes".write(to: notes, atomically: true, encoding: .utf8)
        let job = try await answeredMeeting { job in
            job.state = .waiting
            job.leaveOutAnswer = nil
            job.voicesLeftOut = true
            job.protocolPath = notes
        }
        try expected.write(to: XCTUnwrap(job.transcriptPath), atomically: true, encoding: .utf8)
        let relaunched = meeting.makeQueue()

        relaunched.loadSnapshot()
        await relaunched.awaitProcessing()

        XCTAssertEqual(relaunched.jobs.first?.state, .done)
        XCTAssertFalse(meeting.generator.generateCalled)
        XCTAssertEqual(try String(contentsOf: notes, encoding: .utf8), "notes")
    }

    /// The drive with the transcript is away at the launch. The recording is
    /// gone as well, and is not needed.
    func testOnceWrittenAnUnreadableTranscriptWaitsForRetry() async throws {
        let job = try await answeredMeeting { job in
            job.leaveOutAnswer = nil
            job.voicesLeftOut = true
        }
        let transcript = try XCTUnwrap(job.transcriptPath)
        try FileManager.default.removeItem(at: transcript)
        try FileManager.default.removeItem(at: XCTUnwrap(job.mixPath))
        var relaunched = meeting.makeQueue()
        relaunched.loadSnapshot()
        await relaunched.awaitProcessing()
        XCTAssertEqual(relaunched.jobs.first?.state, .error)
        XCTAssertEqual(relaunched.jobs.first?.error, LeaveOutFailure.finishedTranscriptUnreadable.rawValue)

        // Also by a later launch.
        await relaunched.awaitSnapshotFlush()
        relaunched.retire()
        relaunched = meeting.makeQueue()
        relaunched.loadSnapshot()
        try expected.write(to: transcript, atomically: true, encoding: .utf8)
        XCTAssertTrue(relaunched.retryJob(id: job.id))
        await relaunched.awaitProcessing()

        XCTAssertEqual(relaunched.jobs.first?.state, .done)
        XCTAssertNil(relaunched.jobs.first?.error)
        XCTAssertEqual(meeting.generator.capturedTranscript, expected)
        XCTAssertEqual(meeting.diarization.runCount, 1)
    }

    func testAJobFromBeforeTheAnswerDecodes() async throws {
        let job = try await answeredMeeting()
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(job)) as? [String: Any])
        XCTAssertNotNil(fields.removeValue(forKey: "leaveOutAnswer"), "test premise")

        let old = try JSONDecoder().decode(PipelineJob.self, from: JSONSerialization.data(withJSONObject: fields))

        XCTAssertNil(old.leaveOutAnswer)
        XCTAssertNil(old.voicesLeftOut)
    }
}
