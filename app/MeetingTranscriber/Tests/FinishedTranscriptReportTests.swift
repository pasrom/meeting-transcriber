@testable import Core
@testable import MeetingTranscriber
import os
@testable import Pipeline
@testable import ProtocolGen
@testable import SpeechProcessing
import XCTest

/// Which of the ways a job can end reports a finished transcript, how often,
/// and with which text. A wrong one is silent: a program of the user gets a
/// draft, or words of a voice that was left out.
@MainActor
final class FinishedTranscriptReportTests: XCTestCase {
    private struct Report: Equatable {
        let transcript: FinishedTranscript
        /// That of the job when it was reported.
        let state: JobState?
    }

    // swiftlint:disable:next implicitly_unwrapped_optional
    private var fixture: RetentionQueueFixture!
    private var reports: [Report] = []
    /// In the order they came.
    private var events: [String] = []
    /// What the listener answers: whether it took the event.
    private var taken = true

    override func setUp() async throws {
        try await super.setUp()
        fixture = try RetentionQueueFixture(tmpDir: makeTempDirectory(prefix: "finished_transcript"))
        fixture.enabled = false
    }

    override func tearDown() async throws {
        fixture = nil
        try await super.tearDown()
    }

    // MARK: - A job that runs through

    /// What a new install has: nothing makes notes.
    func testWithoutAProviderTheTranscriptIsReportedOnce() async throws {
        let queue = makeQueue(protocolGen: nil)
        let window = CaptureWindow(
            startedAt: Date(timeIntervalSince1970: 1_780_000_000), endedAt: Date(timeIntervalSince1970: 1_780_001_800),
        )
        let job = try makeJob(title: "Budget", capture: window)

        await run(job, in: queue)

        let path = try XCTUnwrap(queue.jobs.first?.transcriptPath)
        XCTAssertEqual(reports.map(\.transcript), try [FinishedTranscript(
            jobID: job.id, title: MeetingTitle(text: "Budget", origin: .meeting), capture: window,
            path: path, text: String(contentsOf: path, encoding: .utf8),
        )])
        XCTAssertEqual(reports.first?.state, .done)
    }

    func testItComesBeforeTheNotes() async throws {
        try await run(makeJob(), in: makeQueue())
        XCTAssertEqual(events, ["transcript", "notes"])
    }

    func testNotesThatFailedKeepNoTranscriptBack() async throws {
        let generator = MockProtocolGen()
        generator.shouldThrow = true
        try await run(makeJob(), in: makeQueue(protocolGen: generator))
        XCTAssertEqual(events, ["transcript"])
    }

    func testNothingIsReportedWhenNobodyWantsIt() async throws {
        let generator = MockProtocolGen()
        let queue = makeQueue(protocolGen: generator)
        queue.wantsFinishedTranscript = { false }
        var wasKept: [SettledTranscript] = []
        generator.onGenerate = { wasKept = Array(queue.settledTranscripts.values) }
        try await run(makeJob(), in: queue)
        XCTAssertEqual(queue.jobs.first?.state, .done, "test premise")
        XCTAssertEqual(reports, [])
        XCTAssertTrue(wasKept.isEmpty)
    }

    /// With "Save raw transcript separately" off the place is none to rely on,
    /// whether or not notes replace the file.
    func testATranscriptTheJobDoesNotKeepIsReportedWithoutItsPlace() async throws {
        for (name, generator) in [("notes", MockProtocolGen()), ("no provider", nil)] {
            reports = []
            let queue = makeQueue(protocolGen: generator)
            var job = try makeJob(keepsTranscript: false)
            job.useAITitleForFilenames = true
            await run(job, in: queue)

            XCTAssertEqual(reports.count, 1, name)
            XCTAssertNil(reports.first?.transcript.path, name)
            XCTAssertEqual(reports.first?.transcript.text?.contains("Hello world"), true, name)
            XCTAssertEqual(queue.jobs.first?.transcriptPath == nil, generator != nil, "test premise: \(name)")
            XCTAssertEqual(queue.jobs.first?.useAITitleForFilenames, true, name)
        }
    }

    // MARK: - No transcript to rely on

    func testAFailedOrCancelledJobIsNotReported() async throws {
        let generator = MockProtocolGen()
        let queue = makeQueue(protocolGen: generator)
        let job = try makeJob()
        generator.onGenerate = { queue.cancelJob(id: job.id) }
        await run(job, in: queue)
        XCTAssertTrue(generator.generateCalled, "test premise")

        // The draft of a run that failed, and a retry that ends without one.
        let second = makeQueue()
        let failed = try insertable(stem: "failed")
        second.insertJobForTesting(failed)
        second.noteSettledTranscript(of: failed.id, text: "draft")
        second.updateJobState(id: failed.id, to: .error, error: "failed")
        second.updateJobState(id: failed.id, to: .waiting)
        second.updateJobState(id: failed.id, to: .done)

        XCTAssertEqual(reports, [])
    }

    func testAFailedJobRetriedWithSuccessIsReported() async throws {
        let queue = makeQueue()
        var job = try makeJob()
        job.state = .error
        job.error = "failed"
        queue.insertJobForTesting(job)

        XCTAssertTrue(queue.retryJob(id: job.id))
        await queue.awaitProcessing()

        XCTAssertEqual(reports.map(\.transcript.jobID), [job.id])
    }

    /// What a sync service does, say, while the model writes.
    func testAFileThatChangesDuringTheNotesDoesNotReachTheReport() async throws {
        for (name, change) in [("gone", nil), ("other", "an earlier version")] {
            reports = []
            let generator = MockProtocolGen()
            let queue = makeQueue(protocolGen: generator)
            generator.onGenerate = {
                guard let file = queue.jobs.first?.transcriptPath else { return }
                try? FileManager.default.removeItem(at: file)
                try? change?.write(to: file, atomically: true, encoding: .utf8)
            }
            try await run(makeJob(), in: queue)

            XCTAssertEqual(reports.count, 1, name)
            XCTAssertEqual(reports.first?.transcript.text?.contains("Hello world"), true, name)
            XCTAssertEqual(reports.first?.transcript.path == nil, change == nil, "a path names a file that is there: \(name)")
        }
    }

    /// It can lead to a file only the app may read.
    func testTheTextBehindALinkIsNotReported() async throws {
        for generator in [MockProtocolGen(), nil] {
            reports = []
            let queue = makeQueue(protocolGen: generator, parksForNaming: true)
            let job = try makeJob()
            await run(job, in: queue)
            let transcript = try XCTUnwrap(queue.jobs.first?.transcriptPath)
            let other = try writeTranscript("other")
            try FileManager.default.removeItem(at: transcript)
            try FileManager.default.createSymbolicLink(at: transcript, withDestinationURL: other)

            queue.completeSpeakerNaming(jobID: job.id, result: .skipped, source: .dialog)
            await waitFor { queue.jobs.first?.state == .done }

            XCTAssertEqual(reports.map(\.transcript.path), [transcript], "provider: \(generator != nil)")
            XCTAssertNil(reports.first?.transcript.text, "provider: \(generator != nil)")
        }
    }

    /// Neither a place nor a copy: there would be nothing to send.
    func testOneThatIsNeitherKeptNorCopiedIsNotReported() throws {
        let queue = makeQueue()
        var job = try insertable(stem: "foreign")
        job.saveRawTranscriptSeparately = false
        queue.insertJobForTesting(job)
        queue.noteSettledTranscript(of: job.id, text: "text")
        queue.updateJobState(id: job.id, to: .done)
        XCTAssertEqual(reports, [])
    }

    // MARK: - Names

    func testItIsReportedOnceWithTheNamesThatWereSettled() async throws {
        for generator in [MockProtocolGen(), nil] {
            for (result, name) in [
                (PipelineQueue.SpeakerNamingResult.confirmed(["R_SPEAKER_0": "Speaker A"]), "Speaker A:"), (.skipped, "SPEAKER_0:"),
            ] {
                reports = []
                let queue = makeQueue(protocolGen: generator, parksForNaming: true)
                let job = try makeJob()
                await run(job, in: queue)
                XCTAssertEqual(queue.jobs.first?.state, .speakerNamingPending, "test premise")
                XCTAssertEqual(reports, [], "reported before the names were settled")

                queue.completeSpeakerNaming(jobID: job.id, result: result, source: .dialog)
                await waitFor { queue.jobs.first?.state == .done }

                XCTAssertEqual(reports.map(\.transcript.jobID), [job.id], "\(result)")
                XCTAssertEqual(reports.first?.transcript.text?.contains(name), true, "\(result): \(reports.first?.transcript.text ?? "")")
            }
        }
    }

    func testARediarizationIsNotReportedBeforeTheNames() async throws {
        let queue = makeQueue(parksForNaming: true)
        let job = try makeJob()
        await run(job, in: queue)

        queue.completeSpeakerNaming(jobID: job.id, result: .rerun(.exactly(2)))
        for task in queue.naming.lateWork[job.id].map({ Array($0.values) }) ?? [] {
            await task.value
        }
        XCTAssertEqual(queue.jobs.first?.state, .speakerNamingPending, "test premise")
        XCTAssertEqual(reports, [])
    }

    /// The names the user gave are not in the file: it could not be written.
    func testADraftWithoutTheConfirmedNamesIsNotReported() async throws {
        let queue = makeQueue(parksForNaming: true)
        let job = try makeJob()
        await run(job, in: queue)
        let transcript = try XCTUnwrap(queue.jobs.first?.transcriptPath)
        // Written by way of a new file beside it.
        let folder = transcript.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: transcript.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }

        queue.completeSpeakerNaming(jobID: job.id, result: .confirmed(["R_SPEAKER_0": "Speaker A"]), source: .dialog)
        await waitFor { queue.jobs.first?.state == .done }

        XCTAssertFalse(try String(contentsOf: transcript, encoding: .utf8).contains("Speaker A"), "test premise")
        XCTAssertEqual(reports, [])
    }

    /// Nobody settled the names: what they are made from is lost.
    func testARestoredJobWithoutItsNamingDataIsNotReported() async throws {
        let first = makeQueue(parksForNaming: true)
        try await run(makeJob(), in: first)
        await first.awaitSnapshotFlush()
        let slug = try XCTUnwrap(first.jobs.first?.namingSlug)
        try FileManager.default.removeItem(
            at: fixture.recordingsDir.appendingPathComponent("\(slug)\(SpeakerNamingStore.namingJSONSuffix)"),
        )

        let restored = makeQueue(parksForNaming: true)
        restored.loadSnapshot()
        await restored.awaitProcessing()

        XCTAssertEqual(restored.jobs.first?.state, .done, "test premise")
        XCTAssertEqual(reports, [])
    }

    /// Also when the file goes at once, and its text is taken before that.
    func testAVoiceThatWasLeftOutIsNotInTheReport() async throws {
        for saves in [true, false] {
            reports = []
            let meeting = try LeaveVoiceOutFixture(root: makeTempDirectory(prefix: "finished_transcript_voice"))
            meeting.savesTranscript = saves
            let queue = listen(to: meeting.makeQueue())
            let job = try await meeting.waitingJob(in: queue)
            XCTAssertTrue(try meeting.transcript(of: job).contains(LeaveVoiceOutFixture.radioWords), "test premise")
            XCTAssertEqual(reports, [])

            try queue.completeSpeakerNaming(
                jobID: job.id, result: meeting.answer(leavingOut: [LeaveVoiceOutFixture.radio], of: job, in: queue),
            )
            await waitFor { queue.jobs.first?.state == .done }

            XCTAssertEqual(reports.count, 1)
            XCTAssertEqual(reports.first?.transcript.path == nil, !saves)
            let text = try XCTUnwrap(reports.first?.transcript.text)
            XCTAssertTrue(text.contains("Hello all"), text)
            XCTAssertFalse(text.contains(LeaveVoiceOutFixture.radioWords), text)
        }
    }

    /// The answer could not be saved, so the voice is still in the file.
    func testAnAnswerThatCouldNotBeFinishedReportsNothing() async throws {
        let meeting = try LeaveVoiceOutFixture(root: makeTempDirectory(prefix: "finished_transcript_voice"))
        let queue = listen(to: meeting.makeQueue { jobs, url in
            if jobs.contains(where: { $0.leaveOutAnswer != nil }) { throw CocoaError(.fileWriteOutOfSpace) }
            try PipelineSnapshot.save(jobs, to: url)
        })
        let job = try await meeting.waitingJob(in: queue)

        try queue.completeSpeakerNaming(
            jobID: job.id, result: meeting.answer(leavingOut: [LeaveVoiceOutFixture.radio], of: job, in: queue),
        )
        await waitFor(queue.jobs.first?.state == .error, timeout: .seconds(20))

        XCTAssertEqual(queue.jobs.first?.state, .error, "test premise")
        XCTAssertEqual(reports, [])
    }

    /// On a volume that stopped answering, say. The job ends all the same, for
    /// a skip without a provider and for a restored job with its notes, and an
    /// answer that comes later changes nothing.
    func testAReadThatDoesNotAnswerHoldsNoJobBack() async throws {
        let skipping = makeQueue(protocolGen: nil, parksForNaming: true)
        let job = try makeJob()
        await run(job, in: skipping)
        XCTAssertEqual(skipping.jobs.first?.state, .speakerNamingPending, "test premise")

        let killed = makeQueue()
        try killed.insertJobForTesting(insertable(stem: "restored"))
        killed.saveSnapshot()
        await killed.awaitSnapshotFlush()
        let restored = makeQueue()
        restored.loadSnapshot()
        let interrupted = try XCTUnwrap(restored.jobs.first)
        try restored.noteKnownFile(XCTUnwrap(interrupted.transcriptPath), in: fixture.output.withoutLinks, of: interrupted.id)

        let read = HangingRead()
        defer { read.answer(2) }
        var finished: [UUID] = []
        for queue in [skipping, restored] {
            queue.settledFileReadLimit = .milliseconds(50)
            queue.readSettledFile = read.callAsFunction
            queue.onJobStateChange = { job, _, state in
                if state == .done { finished.append(job.id) }
            }
        }
        skipping.completeSpeakerNaming(jobID: job.id, result: .skipped, source: .dialog)
        restored.triggerProcessing()
        await waitFor { finished.count == 2 }
        XCTAssertEqual(Set(finished), [job.id, interrupted.id])
        XCTAssertEqual(read.answered, 0, "test premise")

        read.answer(2)
        await waitFor { read.answered == 2 }
        // The answer is on its way back from the thread.
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(finished.count, 2)
        XCTAssertEqual(reports, [])
        XCTAssertTrue(skipping.settledTranscripts.isEmpty && restored.settledTranscripts.isEmpty)
    }

    /// More of them than the pool of the app's tasks has threads.
    func testManyReadsThatDoNotAnswerStillEndAtTheLimit() async throws {
        let queue = makeQueue(protocolGen: nil)
        let count = ProcessInfo.processInfo.activeProcessorCount * 2
        let read = HangingRead()
        defer { read.answer(count) }
        queue.settledFileReadLimit = .milliseconds(50)
        queue.readSettledFile = read.callAsFunction
        for index in 0 ..< count {
            var job = try insertable(stem: "waiting-\(index)")
            job.state = .speakerNamingPending
            queue.insertJobForTesting(job)
            try queue.noteKnownFile(XCTUnwrap(job.transcriptPath), in: fixture.output.withoutLinks, of: job.id)
        }

        for job in queue.jobs {
            queue.finishWithAcceptedAutoNames(jobID: job.id)
        }
        await waitFor { queue.jobs.allSatisfy { $0.state == .done } }

        XCTAssertEqual(read.answered, 0, "the jobs waited for the reads")
        await waitFor { read.started == count }
        XCTAssertEqual(queue.jobs.count { $0.state == .done }, count)
        XCTAssertEqual(reports, [])
    }

    // MARK: - Notes made later

    /// The transcript was there before, and sending it back to the app for
    /// notes must not start the program again.
    func testNotesFromATranscriptReportNoTranscript() async throws {
        let queue = makeQueue()
        try queue.enqueueNotes(fromTranscripts: [writeTranscript("picked")], pickedByUser: true)
        await queue.awaitProcessing()
        XCTAssertEqual(events, ["notes"])
    }

    /// Nor is it renamed then: somebody was told where it is.
    func testARetryOfFailedNotesLeavesTheReportedTranscriptWhereItIs() async throws {
        for taken in [true, false] {
            (events, reports) = ([], [])
            self.taken = taken
            let generator = MockProtocolGen()
            generator.headingTitle = "Quarterly Budget \(taken)"
            generator.shouldThrow = true
            let first = makeQueue(protocolGen: generator)
            var job = try makeJob()
            job.useAITitleForFilenames = true
            await run(job, in: first)
            await first.awaitSnapshotFlush()
            let path = try XCTUnwrap(reports.first?.transcript.path)

            // After a relaunch, which knows it from the saved list.
            let queue = makeQueue(protocolGen: generator)
            queue.loadSnapshot()
            generator.shouldThrow = false
            XCTAssertTrue(queue.retryMeetingNotes(id: job.id))
            await queue.awaitProcessing()

            XCTAssertEqual(events, ["transcript", "notes"])
            XCTAssertEqual(fixture.exists(path), taken)
            XCTAssertEqual(queue.jobs.first?.transcriptPath == path, taken)
        }
    }

    // MARK: - After a restart

    /// Killed in the notes step, with the notes written or not.
    func testARestoredJobIsReportedOnce() async throws {
        for hasNotes in [true, false] {
            reports = []
            let job = try insertable(stem: "restored-\(hasNotes)")
            if !hasNotes { try FileManager.default.removeItem(at: XCTUnwrap(job.protocolPath)) }
            let killed = makeQueue()
            killed.insertJobForTesting(job)
            killed.saveSnapshot()
            await killed.awaitSnapshotFlush()

            let restored = makeQueue()
            restored.loadSnapshot()
            restored.triggerProcessing()
            await restored.awaitProcessing()

            XCTAssertEqual(restored.jobs.first?.state, .done)
            XCTAssertEqual(reports.map(\.transcript.jobID), [job.id], "notes: \(hasNotes)")
            XCTAssertNil(reports.first?.transcript.text, "not where the app writes its files, so perhaps not its own")
        }
    }

    /// Its transcript was reported when the job first became done.
    func testARestoredRetryThatHadSavedItsNotesReportsOnlyThose() async throws {
        var job = try insertable(stem: "restored-retry")
        job.generatesNotesOnly = true
        job.notesAwaitExport = true
        let killed = makeQueue()
        killed.insertJobForTesting(job)
        killed.saveSnapshot()
        await killed.awaitSnapshotFlush()

        let restored = makeQueue()
        restored.loadSnapshot()
        restored.triggerProcessing()
        await restored.awaitProcessing()

        XCTAssertEqual(restored.jobs.first?.state, .done)
        XCTAssertEqual(events, ["notes"])
    }
}

// MARK: - Fixtures

private extension FinishedTranscriptReportTests {
    func makeQueue(protocolGen: MockProtocolGen? = MockProtocolGen(), parksForNaming: Bool = false) -> PipelineQueue {
        listen(to: fixture.makeQueue(protocolGen: protocolGen, parksForNaming: parksForNaming))
    }

    func listen(to queue: PipelineQueue) -> PipelineQueue {
        queue.onTranscriptFinished = { [weak self, weak queue] transcript in
            self?.events.append("transcript")
            self?.reports.append(Report(
                transcript: transcript, state: queue?.jobs.first?.state,
            ))
            return self?.taken ?? false
        }
        queue.onNotesFinished = { [weak self] _ in
            self?.events.append("notes")
            return true
        }
        return queue
    }

    func run(_ job: PipelineJob, in queue: PipelineQueue) async {
        queue.enqueue(job)
        await queue.awaitProcessing()
    }

    func makeJob(title: String = "Weekly Sync", capture: CaptureWindow? = nil, keepsTranscript: Bool = true) throws -> PipelineJob {
        let recorded = try fixture.makeRecordedJob()
        return PipelineJob(
            meetingTitle: title, appName: "Teams",
            mixPath: recorded.mixPath, appPath: recorded.appPath, micPath: recorded.micPath, micDelay: 0,
            titleOrigin: .meeting, meetingStartTime: recorded.meetingStartTime, capture: capture,
            saveRawTranscriptSeparately: keepsTranscript,
        )
    }

    func writeTranscript(_ stem: String) throws -> URL {
        let url = fixture.output.appendingPathComponent("\(stem).txt")
        try "[Me] Hello".write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    /// A job in its notes step, with its transcript and notes saved.
    func insertable(stem: String) throws -> PipelineJob {
        var job = try makeJob()
        job.state = .generatingProtocol
        job.namingSlug = stem
        job.transcriptPath = try writeTranscript(stem)
        let notes = fixture.output.appendingPathComponent("\(stem).md")
        try "# Notes".write(to: notes, atomically: true, encoding: .utf8)
        job.protocolPath = notes
        return job
    }
}

/// Blocks its thread until it is told to answer, as a read from a volume that
/// stopped answering does. Gives up after a while, so that a job held back by
/// it fails its test instead of hanging the whole run.
private final class HangingRead: Sendable {
    private let gate = DispatchSemaphore(value: 0)
    private let count = OSAllocatedUnfairLock(initialState: (started: 0, answered: 0))

    var started: Int {
        count.withLock { $0.started }
    }

    var answered: Int {
        count.withLock { $0.answered }
    }

    func answer(_ times: Int) {
        for _ in 0 ..< times {
            gate.signal()
        }
    }

    @Sendable
    func callAsFunction(_: URL) -> String? {
        count.withLock { $0.started += 1 }
        _ = gate.wait(timeout: .now() + 20)
        count.withLock { $0.answered += 1 }
        return "late"
    }
}
