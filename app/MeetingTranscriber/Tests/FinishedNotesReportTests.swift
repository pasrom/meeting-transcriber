@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline
@testable import ProtocolGen
@testable import SpeechProcessing
import XCTest

/// Which of the ways a job can end reports finished notes, and how often.
/// A wrong one is silent: a program of the user runs twice, or never.
@MainActor
final class FinishedNotesReportTests: XCTestCase {
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var fixture: RetentionQueueFixture!
    private var reports: [FinishedNotes] = []
    /// What the listener answers: whether it took the event.
    private var taken = true

    override func setUp() async throws {
        try await super.setUp()
        fixture = try RetentionQueueFixture(tmpDir: makeTempDirectory(prefix: "finished_notes"))
        fixture.enabled = false
    }

    override func tearDown() async throws {
        fixture = nil
        try await super.tearDown()
    }

    // MARK: - A job that runs through

    func testAFinishedJobIsReportedOnceWithItsFiles() async throws {
        let queue = makeQueue()
        let window = CaptureWindow(
            startedAt: Date(timeIntervalSince1970: 1_780_000_000), endedAt: Date(timeIntervalSince1970: 1_780_001_800),
        )
        let job = try makeJob(title: "Budget", origin: .meeting, capture: window)

        await run(job, in: queue)

        let finished = try XCTUnwrap(queue.jobs.first)
        XCTAssertEqual(reports, try [FinishedNotes(
            jobID: job.id, title: MeetingTitle(text: "Budget", origin: .meeting), capture: window,
            notesPath: XCTUnwrap(finished.protocolPath), transcriptPath: XCTUnwrap(finished.transcriptPath),
            notesSource: finished.protocolPath?.withoutLinks, transcriptSource: finished.transcriptPath?.withoutLinks,
        )])
        XCTAssertTrue(try fixture.exists(XCTUnwrap(reports.first?.notesPath)))
    }

    /// Nobody took it: the job says nothing about the file.
    func testAnEventNobodyTookLeavesNoMark() async throws {
        taken = false
        let queue = makeQueue()
        try await run(makeJob(), in: queue)
        XCTAssertEqual(reports.count, 1)
        XCTAssertNil(queue.jobs.first?.notesFileInUse)
    }

    func testNothingIsReportedWhenNobodyWantsIt() async throws {
        let queue = makeQueue()
        queue.wantsFinishedNotes = { false }
        try await run(makeJob(), in: queue)
        XCTAssertEqual(queue.jobs.first?.state, .done, "test premise")
        XCTAssertEqual(reports, [])
        XCTAssertNil(queue.jobs.first?.notesFileInUse)
    }

    /// By then the job's files are what they stay: the listener finds the
    /// state done, and what it is told is saved with that state.
    func testTheReportComesWithTheDoneState() async throws {
        let queue = makeQueue()
        var states: [JobState?] = []
        queue.onNotesFinished = { _ in
            states.append(queue.jobs.first?.state)
            return true
        }
        try await run(makeJob(), in: queue)
        await queue.awaitSnapshotFlush()

        XCTAssertEqual(states, [.done])
        let saved = try Data(contentsOf: fixture.logDir.appendingPathComponent("pipeline_queue.json"))
        XCTAssertEqual(try JSONDecoder().decode([PipelineJob].self, from: saved).first?.notesFileInUse, true)
    }

    func testATitleTheAppMadeUpIsReportedAsSuch() async throws {
        let queue = makeQueue()
        try await run(makeJob(origin: .placeholder), in: queue)
        XCTAssertEqual(reports.first?.title.origin, .placeholder)
    }

    /// With the transcript off it is deleted before the report.
    func testATranscriptTheJobDoesNotKeepIsNotNamed() async throws {
        let queue = makeQueue()
        try await run(makeJob(keepsTranscript: false), in: queue)
        XCTAssertEqual(reports.count, 1)
        XCTAssertNil(reports.first?.transcriptPath)
    }

    /// Kept, but moved away by the user meanwhile.
    func testATranscriptThatIsGoneIsNotNamed() throws {
        let queue = makeQueue()
        let job = try insertable(stem: "moved")
        try FileManager.default.removeItem(at: XCTUnwrap(job.transcriptPath))
        queue.insertJobForTesting(job)
        queue.noteSavedNotes(of: job.id)
        queue.updateJobState(id: job.id, to: .done)
        XCTAssertEqual(reports.count, 1)
        XCTAssertNil(reports.first?.transcriptPath)
    }

    /// Also when deleting it failed: the user does not want it as an output.
    func testATranscriptThatCouldNotBeRemovedIsNotNamed() throws {
        let queue = makeQueue()
        var job = try insertable(stem: "kept")
        job.saveRawTranscriptSeparately = false
        // Nothing can be deleted from a folder that is not writable.
        let folder = fixture.output.appendingPathComponent("locked", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let transcript = folder.appendingPathComponent("kept.txt")
        try "[Me] Hello".write(to: transcript, atomically: true, encoding: .utf8)
        job.transcriptPath = transcript
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
        queue.insertJobForTesting(job)
        queue.noteSavedNotes(of: job.id)

        queue.updateJobState(id: job.id, to: .done)

        XCTAssertEqual(queue.jobs.first?.transcriptPath, transcript, "test premise: the removal failed")
        XCTAssertEqual(reports.count, 1)
        XCTAssertNil(reports.first?.transcriptPath)
    }

    // MARK: - Ends without notes

    func testNoNotesNoReport() async throws {
        let failing = MockProtocolGen()
        failing.shouldThrow = true
        for (name, generator) in [("no provider", nil), ("provider failed", failing)] {
            let queue = makeQueue(protocolGen: generator)
            try await run(makeJob(), in: queue)
            XCTAssertEqual(queue.jobs.first?.state, .done, name)
            XCTAssertTrue(reports.isEmpty, name)
        }
    }

    /// The notes could not be written, and a path from an earlier run, whose
    /// file is even there, does not stand in for them.
    func testNotesThatCouldNotBeSavedAreNotReported() async throws {
        let queue = makeQueue()
        var job = try insertable(stem: "20270115_1200_sync")
        let target = fixture.output.appendingPathComponent("not-a-folder")
        try Data().write(to: target)
        job.state = .generatingProtocol
        queue.insertJobForTesting(job)

        try await queue.generateProtocol(
            jobID: job.id, transcript: "[Me] Hello", title: "Sync", protocolsDir: target, speakerNames: [],
        )
        queue.updateJobState(id: job.id, to: .done)

        XCTAssertTrue(try fixture.exists(XCTUnwrap(job.protocolPath)), "test premise: the old file is there")
        XCTAssertTrue(reports.isEmpty)
    }

    /// The same path still on the job, after a run that made no notes.
    func testNotesOfAnEarlierRunAreNotReported() throws {
        let queue = makeQueue()
        let job = try insertable(stem: "earlier")
        queue.insertJobForTesting(job)

        queue.updateJobState(id: job.id, to: .done)

        XCTAssertEqual(queue.jobs.first?.protocolPath, job.protocolPath, "test premise: an old path is left")
        XCTAssertTrue(reports.isEmpty)
    }

    /// Saved, and gone again before the job was done.
    func testNotesThatAreGoneAgainAreNotReported() throws {
        let queue = makeQueue()
        let job = try insertable(stem: "gone")
        queue.insertJobForTesting(job)
        queue.noteSavedNotes(of: job.id)
        try FileManager.default.removeItem(at: XCTUnwrap(job.protocolPath))

        queue.updateJobState(id: job.id, to: .done)

        XCTAssertTrue(reports.isEmpty)
    }

    func testACancelledJobIsNotReported() async throws {
        let generator = MockProtocolGen()
        let queue = makeQueue(protocolGen: generator)
        let job = try makeJob()
        generator.onGenerate = { queue.cancelJob(id: job.id) }
        await run(job, in: queue)
        XCTAssertTrue(generator.generateCalled, "test premise")
        XCTAssertTrue(reports.isEmpty)
    }

    /// A run that failed after its notes were saved, and a retry under the
    /// same ID that ends without any.
    func testNotesOfAFailedRunAreNotReportedByItsRetry() throws {
        let queue = makeQueue()
        let job = try insertable(stem: "retried")
        queue.insertJobForTesting(job)
        queue.noteSavedNotes(of: job.id)
        queue.updateJobState(id: job.id, to: .error, error: "failed")
        XCTAssertTrue(reports.isEmpty)

        queue.updateJobState(id: job.id, to: .waiting)
        queue.updateJobState(id: job.id, to: .done)

        XCTAssertTrue(reports.isEmpty)
    }

    func testAFailedJobRetriedWithSuccessIsReported() async throws {
        let queue = makeQueue()
        var job = try makeJob()
        job.state = .error
        job.error = "failed"
        queue.insertJobForTesting(job)

        XCTAssertTrue(queue.retryJob(id: job.id))
        await queue.awaitProcessing()

        XCTAssertEqual(queue.jobs.first?.state, .done, queue.jobs.first?.error ?? "")
        XCTAssertEqual(reports.map(\.jobID), [job.id])
    }

    // MARK: - Names

    func testNotesAreReportedOnceWhenTheNamesAreSettled() async throws {
        for result in [PipelineQueue.SpeakerNamingResult.confirmed(["SPEAKER_0": "Speaker A"]), .skipped] {
            reports = []
            let queue = makeQueue(parksForNaming: true)
            let job = try makeJob()
            await run(job, in: queue)
            XCTAssertEqual(queue.jobs.first?.state, .speakerNamingPending, "test premise")
            XCTAssertTrue(reports.isEmpty, "reported before the names were settled")

            queue.completeSpeakerNaming(jobID: job.id, result: result, source: .dialog)
            await waitFor { queue.jobs.first?.state == .done }

            XCTAssertEqual(reports.map(\.jobID), [job.id], "\(result)")
            XCTAssertEqual(reports.first?.notesPath, queue.jobs.first?.protocolPath)
        }
    }

    /// A job sent without the dialog accepts the names by itself.
    func testAJobThatSkipsTheDialogIsReportedOnce() async throws {
        let queue = makeQueue(parksForNaming: true)
        var job = try makeJob()
        job.autoSkipNaming = true
        await run(job, in: queue)
        await waitFor { queue.jobs.first?.state == .done }
        XCTAssertEqual(reports.map(\.jobID), [job.id])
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
        XCTAssertTrue(reports.isEmpty)

        queue.completeSpeakerNaming(jobID: job.id, result: .skipped, source: .dialog)
        await waitFor { queue.jobs.first?.state == .done }
        XCTAssertEqual(reports.map(\.jobID), [job.id])
    }

    /// The wait for names ran out at a launch.
    func testNamesAcceptedByAgeAreReportedOnce() async throws {
        let first = makeQueue(parksForNaming: true)
        let job = try makeJob()
        await run(job, in: first)
        await first.awaitSnapshotFlush()

        let restored = makeQueue(parksForNaming: true)
        restored.loadSnapshot()
        restored.cleanupStalePending(maxAge: 0)
        await waitFor { restored.jobs.first?.state == .done }

        XCTAssertEqual(reports.map(\.jobID), [job.id])
    }

    // MARK: - Notes from a transcript

    func testARetryOfFailedNotesIsReported() async throws {
        let generator = MockProtocolGen()
        generator.shouldThrow = true
        let queue = makeQueue(protocolGen: generator)
        let job = try makeJob()
        await run(job, in: queue)
        XCTAssertTrue(reports.isEmpty)

        generator.shouldThrow = false
        XCTAssertTrue(queue.retryMeetingNotes(id: job.id))
        await queue.awaitProcessing()

        XCTAssertEqual(reports.map(\.jobID), [job.id])
    }

    func testNotesFromAPickedTranscriptAreReportedWithIt() async throws {
        let queue = makeQueue()
        let transcript = try writeTranscript("picked")

        let outcome = queue.enqueueNotes(fromTranscripts: [transcript])
        await queue.awaitProcessing()

        XCTAssertEqual(reports.map(\.jobID), outcome.queued)
        XCTAssertEqual(reports.first?.transcriptPath, transcript)
        XCTAssertNil(reports.first?.capture)
        XCTAssertEqual(reports.first?.title.origin, .placeholder)
    }

    /// Notes that were there when the job ran, or appeared while the model
    /// wrote, are somebody else's.
    func testNotesFoundNextToATranscriptAreNotReported() async throws {
        for duringTheCall in [false, true] {
            let stem = "found-\(duringTheCall)"
            let transcript = try writeTranscript(stem)
            let notes = fixture.output.appendingPathComponent("\(stem).md")
            let generator = MockProtocolGen()
            let write = { try? "# By hand".write(to: notes, atomically: true, encoding: .utf8) }
            if duringTheCall { generator.onGenerate = { write() } }
            let queue = makeQueue(protocolGen: generator)
            queue.enqueueNotes(fromTranscripts: [transcript])
            if !duringTheCall { write() }
            await queue.awaitProcessing()

            XCTAssertEqual(queue.jobs.first?.state, .done, stem)
            XCTAssertEqual(generator.generateCalled, duringTheCall, "test premise")
            XCTAssertTrue(reports.isEmpty, stem)
        }
    }

    func testAMissingTranscriptIsNotReported() async throws {
        let queue = makeQueue()
        let transcript = try writeTranscript("missing")
        queue.enqueueNotes(fromTranscripts: [transcript])
        try FileManager.default.removeItem(at: transcript)
        await queue.awaitProcessing()
        XCTAssertEqual(queue.jobs.first?.state, .done)
        XCTAssertTrue(reports.isEmpty)
    }

    // MARK: - After a restart

    /// Killed between writing the notes and the done state: the restore
    /// finishes the job without a second model call, and reports it.
    func testARestoredJobWhoseNotesAreThereIsReportedOnce() async throws {
        let job = try await saveInterrupted(insertable(stem: "restored"))
        let generator = MockProtocolGen()
        let restored = makeQueue(protocolGen: generator)

        restored.loadSnapshot()
        restored.triggerProcessing()
        await restored.awaitProcessing()

        XCTAssertEqual(restored.jobs.first?.state, .done)
        XCTAssertFalse(generator.generateCalled)
        XCTAssertEqual(reports.map(\.jobID), [job.id])

        // Once: the next launch knows nothing of it.
        await restored.awaitSnapshotFlush()
        let next = makeQueue()
        next.loadSnapshot()
        next.triggerProcessing()
        await next.awaitProcessing()
        XCTAssertEqual(reports.count, 1)
    }

    /// The notes went while the app was not running. They are made again from
    /// the transcript, and those are reported.
    func testARestoredJobWhoseNotesAreGoneReportsTheNewOnes() async throws {
        let job = try insertable(stem: "restored-gone")
        try FileManager.default.removeItem(at: XCTUnwrap(job.protocolPath))
        _ = await saveInterrupted(job)
        let generator = MockProtocolGen()
        let restored = makeQueue(protocolGen: generator)

        restored.loadSnapshot()
        restored.triggerProcessing()
        await restored.awaitProcessing()

        XCTAssertTrue(generator.generateCalled)
        XCTAssertEqual(reports.map(\.jobID), [job.id])
        XCTAssertTrue(try fixture.exists(XCTUnwrap(reports.first?.notesPath)))
    }

    /// A notes-only job finds its notes after a restart and ends without one:
    /// it cannot tell whether it wrote them.
    func testARestoredNotesOnlyJobThatFindsNotesIsNotReported() async throws {
        var job = try insertable(stem: "restored-notes")
        job.generatesNotesOnly = true
        _ = await saveInterrupted(job)
        let restored = makeQueue()

        restored.loadSnapshot()
        restored.triggerProcessing()
        await restored.awaitProcessing()

        XCTAssertEqual(restored.jobs.first?.state, .done)
        XCTAssertTrue(reports.isEmpty)
    }

    /// A job that waited for names whose data is lost ends without notes.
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
        XCTAssertTrue(reports.isEmpty)
    }

    // MARK: - Notion

    /// "Skip local Markdown" deletes the notes after the export, unless a
    /// program was told where they are.
    func testATakenReportKeepsTheNotesANotionExportWouldDelete() async throws {
        for taken in [true, false] {
            reports = []
            self.taken = taken
            let queue = makeQueue(notion: skipLocal(RetentionNotionExporter(fail: false)))
            try await run(makeJob(), in: queue)
            await queue.awaitNotionExports()

            XCTAssertEqual(queue.jobs.first?.notionExportStatus, .completed)
            XCTAssertEqual(reports.count, 1)
            XCTAssertEqual(try fixture.exists(XCTUnwrap(reports.first?.notesPath)), taken)
            XCTAssertEqual(queue.jobs.first?.protocolPath != nil, taken)
        }
    }

    /// The report does not wait for Notion: it is there while the export hangs.
    func testTheReportDoesNotWaitForNotion() async throws {
        let exporter = GatedNotionExporter()
        let queue = makeQueue(notion: skipLocal(exporter))
        // Not `run`, which waits for the exports as well.
        try queue.enqueue(makeJob())
        await waitFor { await exporter.startedExports == 1 }
        XCTAssertEqual(reports.count, 1)
        await exporter.release()
        await queue.awaitNotionExports()
        XCTAssertEqual(reports.count, 1)
    }

    /// A failed export retried after a relaunch still keeps the file, although
    /// nobody listens any more, and is no new event.
    func testALaterExportRetryKeepsTheNotesAndReportsNothing() async throws {
        let first = makeQueue(notion: skipLocal(RetentionNotionExporter(fail: true)))
        let job = try makeJob()
        await run(job, in: first)
        await first.awaitNotionExports()
        await first.awaitSnapshotFlush()
        XCTAssertEqual(reports.count, 1)

        let restored = makeQueue(notion: skipLocal(RetentionNotionExporter(fail: false)))
        restored.onNotesFinished = nil
        restored.loadSnapshot()
        let succeeded = await restored.retryNotionExport(id: job.id)

        XCTAssertTrue(succeeded)
        XCTAssertEqual(reports.count, 1)
        XCTAssertTrue(try fixture.exists(XCTUnwrap(reports.first?.notesPath)))
    }

    /// An export that runs on in a replacement queue, as after a settings
    /// change.
    func testAnExportHandedToAnotherQueueKeepsTheNotes() async throws {
        let exporter = GatedNotionExporter(pageCreation: .beforeRelease)
        let first = makeQueue(notion: skipLocal(exporter))
        try first.enqueue(makeJob())
        await waitFor { await exporter.startedExports == 1 }
        await waitFor { first.canHandOverNotionExports(builtHere: true) }

        let second = makeQueue()
        second.adoptJobs(of: first)
        first.retire()
        await exporter.release()
        await second.awaitNotionExports()

        XCTAssertEqual(second.jobs.first?.notionExportStatus, .completed)
        XCTAssertTrue(try fixture.exists(XCTUnwrap(reports.first?.notesPath)))
        XCTAssertEqual(reports.count, 1)
    }

    /// A job nobody was told about has no key for it, like one from a snapshot
    /// written before the mark, and loads.
    func testAJobWithoutTheMarkDecodes() throws {
        let data = try JSONEncoder().encode(makeJob())
        XCTAssertNil(data.range(of: Data("notesFileInUse".utf8)))
        XCTAssertNil(try JSONDecoder().decode(PipelineJob.self, from: data).notesFileInUse)
    }
}

// MARK: - Fixtures

private extension FinishedNotesReportTests {
    func makeQueue(
        protocolGen: MockProtocolGen? = MockProtocolGen(), parksForNaming: Bool = false,
        notion: NotionExportConfiguration? = nil,
    ) -> PipelineQueue {
        let queue = fixture.makeQueue(protocolGen: protocolGen, parksForNaming: parksForNaming, notion: notion)
        queue.onNotesFinished = { [weak self] notes in
            self?.reports.append(notes)
            return self?.taken ?? false
        }
        return queue
    }

    func skipLocal(_ exporter: any NotionExporting) -> NotionExportConfiguration {
        NotionExportConfiguration(exporter: exporter, databaseID: "database-1", skipLocalMarkdown: true)
    }

    func run(_ job: PipelineJob, in queue: PipelineQueue) async {
        queue.enqueue(job)
        await queue.awaitProcessing()
    }

    func makeJob(
        title: String = "Weekly Sync", origin: MeetingTitleOrigin = .meeting, capture: CaptureWindow? = nil,
        keepsTranscript: Bool = true,
    ) throws -> PipelineJob {
        let recorded = try fixture.makeRecordedJob()
        return PipelineJob(
            meetingTitle: title, appName: "Teams",
            mixPath: recorded.mixPath, appPath: recorded.appPath, micPath: recorded.micPath, micDelay: 0,
            titleOrigin: origin, meetingStartTime: recorded.meetingStartTime, capture: capture,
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

    /// Leaves the job in the snapshot as a kill in its notes step would.
    func saveInterrupted(_ job: PipelineJob) async -> PipelineJob {
        let queue = makeQueue()
        queue.insertJobForTesting(job)
        queue.saveSnapshot()
        await queue.awaitSnapshotFlush()
        return job
    }
}
