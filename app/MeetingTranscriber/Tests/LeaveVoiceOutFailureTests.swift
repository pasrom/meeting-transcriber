@testable import Pipeline
@testable import ProtocolGen
@testable import SpeechProcessing
import XCTest

/// An answer that leaves a voice out and cannot be finished at once: an
/// error whose Retry finishes the same answer.
@MainActor
final class LeaveVoiceOutFailureTests: XCTestCase {
    // swiftlint:disable:previous balanced_xctest_lifecycle
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var meeting: LeaveVoiceOutFixture!

    private let radio = LeaveVoiceOutFixture.radio
    private let names = ["SPEAKER_0": "Dana"]
    private let expected = "[00:00] Dana: Hello all\n[00:10] Dana: Let us start\n[00:15] SPEAKER_1: Fine with me"

    override func setUp() async throws {
        try await super.setUp()
        meeting = try LeaveVoiceOutFixture(root: makeTempDirectory(prefix: "leave-voice-out-failure"))
    }

    private func finished(_ queue: PipelineQueue) async throws -> PipelineJob {
        await waitFor(queue.jobs.first?.state == .done)
        await queue.awaitSnapshotFlush()
        return try XCTUnwrap(queue.jobs.first)
    }

    /// A queue that cannot save its jobs while `fails` says so for them.
    private func queue(failing fails: @escaping @Sendable ([PipelineJob]) -> Bool) -> PipelineQueue {
        meeting.makeQueue { jobs, url in
            if fails(jobs) { throw CocoaError(.fileWriteOutOfSpace) }
            try PipelineSnapshot.save(jobs, to: url)
        }
    }

    private func confirm(_ job: PipelineJob, in queue: PipelineQueue) async throws {
        try XCTAssertNil(queue.completeSpeakerNaming(
            jobID: job.id, result: meeting.answer(leavingOut: [radio], of: job, in: queue, names: names),
        ))
        await waitFor(queue.naming.lateWork[job.id] == nil, timeout: .seconds(20))
    }

    /// A later launch of the app, from what `queue` left on disk.
    private func relaunch(after queue: PipelineQueue) async -> PipelineQueue {
        await queue.awaitSnapshotFlush()
        queue.retire()
        let relaunched = meeting.makeQueue()
        relaunched.loadSnapshot()
        return relaunched
    }

    /// Finished as if nothing had gone wrong, without the recording.
    private func assertRetryFinishes(_ job: PipelineJob, in queue: PipelineQueue, _ when: String) async throws {
        XCTAssertEqual(queue.jobs.first?.state, .error, when)
        XCTAssertTrue(queue.canRetryJob(id: job.id), when)
        XCTAssertTrue(queue.retryJob(id: job.id), when)
        let done = try await finished(queue)

        XCTAssertEqual(try meeting.transcript(of: done), expected, when)
        XCTAssertEqual(meeting.generator.capturedTranscript, expected, when)
        XCTAssertEqual(meeting.filesWithRadio(), [], when)
        XCTAssertNotNil(JobStatusDTO(job: done).transcriptPath, when)
        XCTAssertEqual(meeting.diarization.runCount, 1, "\(when): made again from the recording")
        XCTAssertEqual(meeting.speakers.loadDB().map(\.name), ["Dana"], when)
        XCTAssertEqual(meeting.speakers.loadDB().map(\.useCount), [1], "\(when): learned once")
        await waitFor { await !self.meeting.recognitionLog.loadRecent(within: 3600).isEmpty }
        let rows = await meeting.recognitionLog.loadRecent(within: 3600)
        XCTAssertEqual(rows.map(\.label).sorted(), ["SPEAKER_0", "SPEAKER_1"], "\(when): logged once")
    }

    /// Nothing is changed before the answer is on disk, and it is not lost for
    /// being late: Retry saves it again.
    func testAnAnswerThatCannotBeSavedIsAnErrorAndRetryFinishesIt() async throws {
        let isFixed = Flag()
        let queue = queue { jobs in !isFixed.isSet && jobs.contains { $0.leaveOutAnswer != nil } }
        let job = try await meeting.waitingJob(in: queue)
        let draft = try meeting.transcript(of: job)

        try await confirm(job, in: queue)

        XCTAssertEqual(queue.jobs.first?.error, LeaveOutFailure.answerNotSaved.rawValue)
        XCTAssertEqual(try meeting.transcript(of: job), draft)
        XCTAssertEqual(meeting.speakers.loadDB().map(\.name), [])
        XCTAssertTrue(SpeakerNamingStore(outputDir: meeting.output).hasNamingData(slug: job.namingSlug))
        // Still not saved: the same error, and nothing changed.
        XCTAssertTrue(queue.retryJob(id: job.id))
        await waitFor(queue.naming.lateWork[job.id] == nil, timeout: .seconds(20))
        XCTAssertEqual(queue.jobs.first?.error, LeaveOutFailure.answerNotSaved.rawValue)
        XCTAssertEqual(try meeting.transcript(of: job), draft)

        isFixed.set()
        try await assertRetryFinishes(job, in: queue, "once it can be saved")
    }

    /// The save takes longer than the app waits for it, and succeeds. Then the
    /// answer is on disk, so the app must not say that it was not taken.
    func testAnAnswerThatIsSavedLateIsKept() async throws {
        for restarts in [false, true] {
            let when = restarts ? "after a restart" : "at once"
            meeting = try LeaveVoiceOutFixture(root: makeTempDirectory(prefix: "leave-voice-out-late"))
            let isReleased = Flag()
            var queue = meeting.makeQueue { jobs, url in
                while !isReleased.isSet, jobs.contains(where: { $0.leaveOutAnswer != nil }) { usleep(10000) }
                try PipelineSnapshot.save(jobs, to: url)
            }
            let job = try await meeting.waitingJob(in: queue)
            let draft = try meeting.transcript(of: job)
            try await confirm(job, in: queue)
            XCTAssertEqual(queue.jobs.first?.error, LeaveOutFailure.answerNotSaved.rawValue, when)
            XCTAssertEqual(try meeting.transcript(of: job), draft, when)

            isReleased.set()
            await queue.awaitSnapshotFlush()
            let onDisk = try XCTUnwrap(PipelineSnapshot.load(from: meeting.log)?.first, when)
            XCTAssertNotNil(onDisk.leaveOutAnswer, when)
            if restarts { queue = await relaunch(after: queue) }
            try await assertRetryFinishes(job, in: queue, when)
        }
    }

    /// The answer would go with the job, and the file would keep the voice.
    func testAnAnswerAtWorkCannotBeCancelledOnlyDismissedOnceItFailed() async throws {
        let isReleased = Flag()
        let queue = meeting.makeQueue { jobs, url in
            while !isReleased.isSet, jobs.contains(where: { $0.leaveOutAnswer != nil }) { usleep(10000) }
            try PipelineSnapshot.save(jobs, to: url)
        }
        defer { isReleased.set() }
        let job = try await meeting.waitingJob(in: queue)
        try XCTAssertNil(queue.completeSpeakerNaming(
            jobID: job.id, result: meeting.answer(leavingOut: [radio], of: job, in: queue),
        ))
        XCTAssertEqual(queue.jobs.first?.state, .generatingProtocol, "test premise")

        queue.cancelJob(id: job.id)
        XCTAssertEqual(queue.jobs.map(\.id), [job.id])

        await waitFor(queue.jobs.first?.state == .error, timeout: .seconds(20))
        queue.removeJob(id: job.id)
        XCTAssertEqual(queue.jobs.map(\.id), [])
        XCTAssertEqual(meeting.filesWithRadio().filter { $0.hasSuffix(".json") }, [], "what could rebuild it goes too")
    }

    /// With a drive away the launch may have read an older copy from another
    /// folder, whose labels are other voices.
    func testRetryReadsTheSpeakerDataOfTheAnswerAgain() async throws {
        let isFixed = Flag()
        let queue = queue { jobs in !isFixed.isSet && jobs.contains { $0.leaveOutAnswer != nil } }
        let job = try await meeting.waitingJob(in: queue)
        try await confirm(job, in: queue)
        isFixed.set()
        var other = try XCTUnwrap(queue.naming.speakerNamingDataByJob[job.id])
        other.transcript = try PipelineQueue.SpeakerNamingData.TranscriptSource(segments: XCTUnwrap(other.transcript).segments)
        queue.naming.speakerNamingDataByJob[job.id] = other

        try await assertRetryFinishes(job, in: queue, "with another transcript in memory")
    }

    /// Notes from before the answer would pass for those still to be made.
    func testNotesFromBeforeTheAnswerAreMadeAgain() async throws {
        let isApplied = Flag()
        let queue = queue { jobs in
            defer { if jobs.contains(where: { $0.voicesLeftOut == true }) { isApplied.set() } }
            return isApplied.isSet
        }
        let job = try await meeting.waitingJob(in: queue)
        let old = meeting.output.appendingPathComponent("old.md")
        try "traffic jam".write(to: old, atomically: true, encoding: .utf8)
        queue.jobs[0].protocolPath = old
        try await confirm(job, in: queue)
        await queue.awaitSnapshotFlush()
        // What a launch finds when the app ended while the notes were made.
        let onDisk = try XCTUnwrap(PipelineSnapshot.load(from: meeting.log))
        XCTAssertEqual(onDisk.map(\.voicesLeftOut), [true], "test premise")
        PipelineSnapshotStore.save(onDisk, to: meeting.log, using: PipelineSnapshot.save)
        meeting.generator.capturedTranscript = nil

        let done = try await finished(relaunch(after: queue))

        XCTAssertEqual(meeting.generator.capturedTranscript, expected)
        XCTAssertNotEqual(done.protocolPath, old)
    }

    /// Retry makes it from the files next to the transcript.
    func testAFailedAnswerDoesNotHoldTheLaunchBackForItsRecording() async throws {
        let queue = meeting.makeQueue()
        var job = try await meeting.waitingJob(in: queue)
        job.state = .error
        XCTAssertEqual(job.foldersNeededByRestore.count, 1, "test premise")
        job.voicesLeftOut = true
        XCTAssertEqual(job.foldersNeededByRestore, [])
    }

    /// The folder takes no new file, so the transcript cannot be replaced.
    func testAFailedWriteIsAnErrorAndRetryFinishesTheAnswer() async throws {
        for restarts in [false, true] {
            let when = restarts ? "after a restart" : "at once"
            meeting = try LeaveVoiceOutFixture(root: makeTempDirectory(prefix: "leave-voice-out-unwritten"))
            var queue = meeting.makeQueue()
            let job = try await meeting.waitingJob(in: queue)
            let draft = try meeting.transcript(of: job)
            let folder = try XCTUnwrap(job.transcriptPath).deletingLastPathComponent().path
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder)
            addTeardownBlock { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder) }
            try await confirm(job, in: queue)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder)
            try FileManager.default.removeItem(at: XCTUnwrap(job.mixPath))
            if restarts { queue = await relaunch(after: queue) }

            let failed = try XCTUnwrap(queue.jobs.first, when)
            XCTAssertEqual(failed.error, LeaveOutFailure.transcriptNotWritten.rawValue, when)
            XCTAssertEqual(try meeting.transcript(of: job), draft, when)
            XCTAssertEqual(meeting.speakers.loadDB().map(\.name), [], when)
            XCTAssertFalse(meeting.generator.generateCalled, when)
            XCTAssertNil(JobStatusDTO(job: failed).transcriptPath, "\(when): the file still has the voice")
            XCTAssertFalse(queue.canRetryMeetingNotes(id: job.id), when)
            XCTAssertEqual(
                queue.completeSpeakerNaming(jobID: job.id, result: .skipped), .notAwaitingNaming, "\(when): it is final",
            )
            try await assertRetryFinishes(job, in: queue, when)
        }
    }

    /// Without the saved job a restart needs the naming data, so that stays,
    /// and the notes are not made.
    func testUntilItIsSavedThatTheVoicesAreOutNothingIsDeletedOrPublished() async throws {
        for restarts in [false, true] {
            let when = restarts ? "after a restart" : "at once"
            meeting = try LeaveVoiceOutFixture(root: makeTempDirectory(prefix: "leave-voice-out-unsaved"))
            let isFixed = Flag()
            var queue = queue { jobs in !isFixed.isSet && jobs.contains { $0.voicesLeftOut == true } }
            let job = try await meeting.waitingJob(in: queue)
            try await confirm(job, in: queue)
            isFixed.set()

            XCTAssertEqual(queue.jobs.first?.error, LeaveOutFailure.notRecorded.rawValue, when)
            XCTAssertEqual(try meeting.transcript(of: job), expected, when)
            XCTAssertFalse(meeting.generator.generateCalled, when)
            XCTAssertEqual(meeting.speakers.loadDB().map(\.name), [], when)
            XCTAssertTrue(SpeakerNamingStore(outputDir: meeting.output).hasNamingData(slug: job.namingSlug), when)
            if restarts { queue = await relaunch(after: queue) }
            try await assertRetryFinishes(job, in: queue, when)
        }
    }

    /// With the transcript kept for the error only, it goes with the notes
    /// after all, and the warning that said so goes too.
    func testAFinishedRetryDoesNotSayThatTheTranscriptWasKept() async throws {
        meeting.savesTranscript = false
        let isFixed = Flag()
        let queue = queue { jobs in !isFixed.isSet && jobs.contains { $0.voicesLeftOut == true } }
        let job = try await meeting.waitingJob(in: queue)
        try await confirm(job, in: queue)
        XCTAssertEqual(queue.jobs.first?.warnings, [PipelineQueue.rawTranscriptRetainedOnErrorWarning], "test premise")
        isFixed.set()

        XCTAssertTrue(queue.retryJob(id: job.id))
        let done = try await finished(queue)

        XCTAssertEqual(done.warnings, [])
        XCTAssertNil(done.transcriptPath)
    }

    /// Not even the error gets to the disk, only the answer did.
    func testAfterNoLaterSaveTheNextLaunchFinishesTheAnswer() async throws {
        let isAnswered = Flag()
        let queue = queue { jobs in
            defer { if jobs.contains(where: { $0.leaveOutAnswer != nil }) { isAnswered.set() } }
            return isAnswered.isSet
        }
        let job = try await meeting.waitingJob(in: queue)
        try await confirm(job, in: queue)
        XCTAssertEqual(queue.jobs.first?.state, .error, "test premise")

        // A launch has only the file, not the state this process still owes it.
        await queue.awaitSnapshotFlush()
        let onDisk = try XCTUnwrap(PipelineSnapshot.load(from: meeting.log))
        XCTAssertEqual(onDisk.map(\.state), [.generatingProtocol], "test premise")
        PipelineSnapshotStore.save(onDisk, to: meeting.log, using: PipelineSnapshot.save)

        let relaunched = await relaunch(after: queue)
        let done = try await finished(relaunched)

        XCTAssertEqual(try meeting.transcript(of: done), expected)
        XCTAssertEqual(meeting.filesWithRadio(), [])
    }

    // MARK: - What the answer needs

    /// Two ways to write one letter are equal as text, not as a file.
    func testATranscriptThatOnlyLooksTheSameIsAChangedOne() async throws {
        meeting.engine.segmentsToReturn[0] = TimestampedSegment(start: 0, end: 4, text: "Hello Andr\u{E9}")
        let queue = meeting.makeQueue()
        let job = try await meeting.waitingJob(in: queue)
        let draft = try meeting.transcript(of: job)
        let edited = draft.replacingOccurrences(of: "\u{E9}", with: "e\u{301}", options: .literal)
        XCTAssertEqual(edited, draft, "test premise")
        XCTAssertNotEqual(Data(edited.utf8), Data(draft.utf8), "test premise")
        try Data(edited.utf8).write(to: XCTUnwrap(job.transcriptPath))

        XCTAssertEqual(
            try queue.completeSpeakerNaming(jobID: job.id, result: meeting.answer(leavingOut: [radio], of: job, in: queue)),
            .leaveOutTranscriptChanged,
        )
    }

    /// A restart finds only what is on disk, so a re-run whose segments are not
    /// offers no voice to leave out.
    func testARerunThatCouldNotBeStoredOffersNoVoice() async throws {
        let queue = meeting.makeQueue()
        let job = try await meeting.waitingJob(in: queue)
        let file = try meeting.output.appendingPathComponent(
            "recordings/\(XCTUnwrap(job.namingSlug))\(SpeakerNamingStore.namingJSONSuffix)",
        )
        try FileManager.default.removeItem(at: file)
        // A folder under the file's name.
        try FileManager.default.createDirectory(at: file.appendingPathComponent("x"), withIntermediateDirectories: true)

        queue.completeSpeakerNaming(jobID: job.id, result: .rerun(.auto))
        await waitFor(queue.naming.lateWork[job.id] == nil)

        let data = try XCTUnwrap(queue.speakerNamingData(forJobID: job.id))
        XCTAssertNil(data.transcript)
    }

    /// The labels are other voices after a re-run, so what was suggested before
    /// it says nothing about them.
    func testTheLogComparesWithWhatTheRerunSuggested() async throws {
        meeting.speakers.updateDB(mapping: ["a": "Kim"], embeddings: ["a": [1, 0, 0]], speakingTimes: ["a": 60])
        let queue = meeting.makeQueue()
        let job = try await meeting.waitingJob(in: queue)
        XCTAssertEqual(queue.speakerNamingData(forJobID: job.id)?.mapping["SPEAKER_0"], "Kim", "test premise")
        let first = try XCTUnwrap(meeting.diarization.resultToReturn)
        meeting.diarization.resultToReturn = DiarizationResult(
            segments: first.segments, speakingTimes: first.speakingTimes, autoNames: [:],
            embeddings: ["SPEAKER_0": [0, 1, 0], "SPEAKER_1": [1, 0, 0], radio: [0, 0, 1]],
        )
        queue.completeSpeakerNaming(jobID: job.id, result: .rerun(.auto))
        await waitFor(queue.naming.lateWork[job.id] == nil)

        queue.completeSpeakerNaming(jobID: job.id, result: .confirmed([:]))
        _ = try await finished(queue)

        await waitFor { await !self.meeting.recognitionLog.loadRecent(within: 3600).isEmpty }
        let rows = await meeting.recognitionLog.loadRecent(within: 3600)
        XCTAssertEqual(rows.first { $0.label == "SPEAKER_1" }?.autoName, "Kim")
        XCTAssertNotEqual(rows.first { $0.label == "SPEAKER_0" }?.autoName, "Kim")
    }
}
