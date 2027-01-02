@testable import Core
@testable import Pipeline
@testable import ProtocolGen
@testable import SpeechProcessing
import XCTest

/// The notes are written and the app asks for the Notion token, which can wait
/// for the user. Ended there, it has the notes: they are not made again, and
/// the export they are still owed is sent, once.
@MainActor
final class NotesSavedBeforeCredentialsTests: XCTestCase {
    // swiftlint:disable:previous balanced_xctest_lifecycle
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var dir: URL!
    private let exporter = CountingExporter()

    override func setUp() async throws {
        try await super.setUp()
        dir = try makeTempDirectory(prefix: "notes-before-credentials")
    }

    private actor CountingExporter: NotionExporting {
        private(set) var exports: [(markdown: String, tags: [String])] = []
        private var isOffline = false

        func setOffline(_ offline: Bool) {
            isOffline = offline
        }

        // swiftlint:disable:next function_parameter_count
        func exportMeeting(
            title _: String, date _: Date?, tags: [String], markdown: String, transcript _: String?,
            existingPageID _: String?, onPageCreated _: @Sendable (NotionPageResult) async -> Void,
        ) throws -> NotionPageResult {
            if isOffline { throw URLError(.notConnectedToInternet) }
            exports.append((markdown, tags))
            return NotionPageResult(pageID: "page-1")
        }
    }

    private var isReady: NotionExportResolution {
        .ready(NotionExportConfiguration(exporter: exporter, databaseID: "database-1", speakerTagsEnabled: true))
    }

    private var ready: @MainActor () async -> NotionExportResolution {
        { [isReady] in isReady }
    }

    private func makeQueue(
        generator: MockProtocolGen,
        snapshotWriter: @escaping @Sendable ([PipelineJob], URL) throws -> Void = PipelineSnapshot.save,
        notion: @escaping @MainActor () async -> NotionExportResolution,
    ) -> PipelineQueue {
        let engine = MockEngine()
        engine.segmentsToReturn = [TimestampedSegment(start: 0, end: 5, text: "Hello everyone")]
        let diarization = MockDiarization()
        diarization.resultToReturn = DiarizationResult(
            segments: [.init(start: 0, end: 5, speaker: "SPEAKER_0")], speakingTimes: ["SPEAKER_0": 5],
            autoNames: ["SPEAKER_0": "Dana"], embeddings: nil,
        )
        return PipelineQueue(
            engine: engine, diarizationFactory: { diarization }, protocolGeneratorFactory: { generator },
            outputDir: dir, logDir: dir, stagingDir: dir.appendingPathComponent("staging"), diarizeEnabled: true,
            snapshotWriter: snapshotWriter, notionExportConfigurationProvider: notion, inFlightRuns: InFlightRunRegistry(),
        )
    }

    /// Runs `start` in `queue` until it waits for the token, and ends the app there.
    private func quitWhileAsking(_ queue: PipelineQueue, _ gate: AsyncGate, _ start: () throws -> Void) async throws {
        addTeardownBlock { await gate.open() }
        try start()
        await waitFor { await gate.hasWaiter }
        await queue.awaitSnapshotFlush()
        queue.retire()
    }

    private func enqueueMeeting(in queue: PipelineQueue, template: ProtocolTemplateID? = nil, keepsTranscript: Bool = true) throws {
        var job = try PipelineJob(
            meetingTitle: "Sync", appName: "Teams",
            mixPath: createTestAudioFile(in: dir), appPath: nil, micPath: nil, micDelay: 0,
            protocolTemplate: template,
        )
        job.saveRawTranscriptSeparately = keepsTranscript
        queue.enqueue(job)
    }

    private func waiting(on gate: AsyncGate) -> @MainActor () async -> NotionExportResolution {
        { [isReady] in
            await gate.wait()
            return isReady
        }
    }

    /// The notes that are there go to Notion, and nothing is left to do.
    private func assertOnlyTheExportIsOwed(
        by relaunched: PipelineQueue, generator: MockProtocolGen, file: StaticString = #filePath, line: UInt = #line,
    ) async throws {
        let job = try XCTUnwrap(relaunched.jobs.first, file: file, line: line)
        XCTAssertEqual(job.state, .done, file: file, line: line)
        XCTAssertFalse(generator.generateCalled, "the notes were made again", file: file, line: line)
        await waitFor(relaunched.jobs.first?.notionExportStatus == .completed, file: file, line: line)
        XCTAssertEqual(relaunched.jobs.first?.warnings, [], file: file, line: line)
        XCTAssertNil(relaunched.jobs.first?.notesAwaitExport, file: file, line: line)
        let exports = await exporter.exports
        XCTAssertEqual(exports.count, 1, file: file, line: line)
        XCTAssertTrue(exports.first?.markdown.contains("first answer") ?? false, file: file, line: line)
        XCTAssertEqual(exports.first?.tags, ["Dana"], file: file, line: line)
    }

    private func firstAnswer() -> MockProtocolGen {
        let generator = MockProtocolGen()
        generator.closingNotes = " first answer"
        return generator
    }

    func testAQuitWhileTheTokenIsReadKeepsTheNotesAndSendsThem() async throws {
        let gate = AsyncGate()
        let queue = makeQueue(generator: firstAnswer(), notion: waiting(on: gate))
        try await quitWhileAsking(queue, gate) { try enqueueMeeting(in: queue) }
        let second = MockProtocolGen()
        var reads = 0
        let relaunched = makeQueue(generator: second) { [isReady] in
            reads += 1
            return isReady
        }

        relaunched.loadSnapshot()
        await relaunched.awaitProcessing()

        try await assertOnlyTheExportIsOwed(by: relaunched, generator: second)
        XCTAssertEqual(reads, 1)
    }

    /// The notes say which template they are from, also after a quit.
    func testTheWarningAboutTheTemplateSurvivesTheQuit() async throws {
        let gate = AsyncGate()
        let gone = ProtocolTemplateID.file(name: "Gone")
        let queue = makeQueue(generator: firstAnswer(), notion: waiting(on: gate))
        try await quitWhileAsking(queue, gate) { try enqueueMeeting(in: queue, template: gone) }
        let relaunched = makeQueue(generator: MockProtocolGen()) { .disabled }

        relaunched.loadSnapshot()
        await relaunched.awaitProcessing()

        XCTAssertEqual(relaunched.jobs.first?.warnings, [ProtocolTemplateStore.fallbackWarning(for: gone)])
    }

    /// The saved notes are gone at the next launch: they are made again, and
    /// what the earlier run was owed counts no more.
    func testNotesThatAreGoneAreMadeAgain() async throws {
        let gate = AsyncGate()
        let queue = makeQueue(generator: firstAnswer(), notion: waiting(on: gate))
        try await quitWhileAsking(queue, gate) { try enqueueMeeting(in: queue) }
        try FileManager.default.removeItem(at: XCTUnwrap(queue.jobs.first?.protocolPath))
        let second = MockProtocolGen()
        let relaunched = makeQueue(generator: second) { .disabled }

        relaunched.loadSnapshot()

        XCTAssertNil(relaunched.jobs.first?.notesAwaitExport)
        await relaunched.awaitProcessing()
        XCTAssertTrue(second.generateCalled)
        XCTAssertEqual(relaunched.jobs.first?.state, .done)
        XCTAssertNil(relaunched.jobs.first?.notesAwaitExport)
    }

    /// Notes and export of an earlier run, and the app ended while new notes
    /// were being made: nothing says that these are owed an export.
    func testNotesOfAnEarlierRunAreNotSent() async throws {
        let queue = makeQueue(generator: firstAnswer()) { [isReady] in isReady }
        try enqueueMeeting(in: queue)
        await queue.awaitProcessing()
        await queue.awaitNotionExports()
        var job = try XCTUnwrap(queue.jobs.first)
        XCTAssertEqual(job.notionExportStatus, .completed, "test premise")
        await queue.awaitSnapshotFlush()
        queue.retire()
        job.state = .generatingProtocol
        try PipelineSnapshot.save([job], to: dir)
        let relaunched = makeQueue(generator: MockProtocolGen()) { [isReady] in isReady }

        relaunched.loadSnapshot()
        await relaunched.awaitProcessing()
        await relaunched.awaitNotionExports()

        XCTAssertEqual(relaunched.jobs.first?.state, .done)
        XCTAssertEqual(relaunched.jobs.first?.notionExportStatus, .completed)
        let exports = await exporter.exports
        XCTAssertEqual(exports.count, 1, "only the first run's")
    }

    /// Nor do they stand in for new ones: with the transcript not kept beside
    /// the notes, it goes once there are notes.
    func testATranscriptStaysWhenItsNotesAreGoneAndNewOnesFail() async throws {
        let gate = AsyncGate()
        let queue = makeQueue(generator: firstAnswer(), notion: waiting(on: gate))
        try await quitWhileAsking(queue, gate) { try enqueueMeeting(in: queue, keepsTranscript: false) }
        try FileManager.default.removeItem(at: XCTUnwrap(queue.jobs.first?.protocolPath))
        let failing = MockProtocolGen()
        failing.shouldThrow = true
        let relaunched = makeQueue(generator: failing) { .disabled }

        relaunched.loadSnapshot()
        await relaunched.awaitProcessing()

        let job = try XCTUnwrap(relaunched.jobs.first)
        XCTAssertEqual(job.state, .done)
        XCTAssertTrue(failing.generateCalled, "test premise")
        XCTAssertTrue(try FileManager.default.fileExists(atPath: XCTUnwrap(job.transcriptPath).path))
        XCTAssertTrue(job.hasRetryableMeetingNotes)
    }

    /// The drive with the notes goes while `queue` asks for the token, and the
    /// network with it. Once both are back, Retry has to work.
    private func assertRetryWorksOnceTheDriveIsBack(
        in queue: PipelineQueue, askingAt gate: AsyncGate, file: StaticString = #filePath, line: UInt = #line,
    ) async throws {
        let (folder, away) = (dir.appendingPathComponent("protocols"), dir.appendingPathComponent("away"))
        try FileManager.default.moveItem(at: folder, to: away)
        await exporter.setOffline(true)
        await gate.open()
        await queue.awaitProcessing()
        await queue.awaitNotionExports()
        let job = try XCTUnwrap(queue.jobs.first, file: file, line: line)
        XCTAssertEqual(job.state, .done, file: file, line: line)
        XCTAssertEqual(job.notionExportStatus, .failed, "test premise", file: file, line: line)
        XCTAssertEqual(
            job.warnings.filter { $0.hasPrefix("Raw transcript") }, ["Raw transcript could not be removed"], file: file, line: line,
        )

        try? FileManager.default.removeItem(at: folder)
        try FileManager.default.moveItem(at: away, to: folder)
        await exporter.setOffline(false)
        let sent = await queue.retryNotionExport(id: job.id)

        XCTAssertTrue(sent, file: file, line: line)
        let exports = await exporter.exports
        XCTAssertEqual(exports.count, 1, file: file, line: line)
        let transcript = try XCTUnwrap(queue.jobs.first?.transcriptPath, file: file, line: line)
        XCTAssertTrue(FileManager.default.fileExists(atPath: transcript.path), file: file, line: line)
    }

    /// Out of reach is not gone: this run wrote these notes.
    func testNotesOutOfReachWhenTheMeetingEndsCanBeSentLater() async throws {
        let gate = AsyncGate()
        let queue = makeQueue(generator: firstAnswer(), notion: waiting(on: gate))
        addTeardownBlock { await gate.open() }
        try enqueueMeeting(in: queue, keepsTranscript: false)
        await waitFor { await gate.hasWaiter }

        try await assertRetryWorksOnceTheDriveIsBack(in: queue, askingAt: gate)
    }

    func testNotesOutOfReachWhenARestoreEndsCanBeSentLater() async throws {
        let (first, again) = (AsyncGate(), AsyncGate())
        let queue = makeQueue(generator: firstAnswer(), notion: waiting(on: first))
        try await quitWhileAsking(queue, first) { try enqueueMeeting(in: queue, keepsTranscript: false) }
        let relaunched = makeQueue(generator: MockProtocolGen(), notion: waiting(on: again))
        addTeardownBlock { await again.open() }
        relaunched.loadSnapshot()
        await waitFor { await again.hasWaiter }

        try await assertRetryWorksOnceTheDriveIsBack(in: relaunched, askingAt: again)
    }

    /// An export of earlier notes was still running: it may have made its page.
    func testAnExportStillRunningAtTheQuitWaitsForRetry() async throws {
        let gate = AsyncGate()
        let queue = makeQueue(generator: firstAnswer(), notion: waiting(on: gate))
        try await quitWhileAsking(queue, gate) { try enqueueMeeting(in: queue) }
        var job = try XCTUnwrap(PipelineSnapshot.load(from: dir)?.first)
        job.beginNotionExport(speakerNames: ["Earlier"])
        try PipelineSnapshot.save([job], to: dir)
        let second = MockProtocolGen()
        let relaunched = makeQueue(generator: second) { [isReady] in isReady }

        relaunched.loadSnapshot()
        await relaunched.awaitProcessing()
        await relaunched.awaitNotionExports()

        XCTAssertFalse(second.generateCalled)
        var exports = await exporter.exports
        XCTAssertEqual(exports.count, 0)
        XCTAssertEqual(relaunched.jobs.first?.warnings, ["Notion export failed (interrupted when the app quit); saved locally as backup"])
        let sent = await relaunched.retryNotionExport(id: job.id)
        XCTAssertTrue(sent)
        exports = await exporter.exports
        XCTAssertEqual(exports.map(\.tags), [["Dana"]])
    }

    // MARK: - Before a page is made

    private func cannotSaveTheStart(until diskHasRoom: Flag) -> @Sendable ([PipelineJob], URL) throws -> Void {
        { jobs, url in
            if !diskHasRoom.isSet, jobs.contains(where: { $0.notionExportStatus == .inProgress }) { throw CocoaError(.fileWriteOutOfSpace) }
            try PipelineSnapshot.save(jobs, to: url)
        }
    }

    private func finishWithNotesThatCannotBeSaved(in queue: PipelineQueue) async throws {
        var job = PipelineJob(meetingTitle: "Sync", appName: "Teams", mixPath: nil, appPath: nil, micPath: nil, micDelay: 0)
        job.state = .generatingProtocol
        // Of an earlier run, and no copy of these.
        let earlier = dir.appendingPathComponent("earlier.md")
        try "# Earlier notes".write(to: earlier, atomically: true, encoding: .utf8)
        job.protocolPath = earlier
        queue.insertJobForTesting(job)
        let readOnly = try makeTempDirectory(prefix: "read-only-notes")
        try makeReadOnly(readOnly.path)

        try await queue.generateProtocol(jobID: job.id, transcript: "[Speaker A] Hello", title: "Sync", protocolsDir: readOnly)
        queue.updateJobState(id: job.id, to: .done)
        await queue.awaitNotionExports()
    }

    /// The earlier notes still named on the job are not the ones that failed.
    func testEarlierNotesAreNotSentForOnesThatCouldNotBeSaved() async throws {
        await exporter.setOffline(true)
        let queue = makeQueue(generator: firstAnswer(), notion: ready)
        try await finishWithNotesThatCannotBeSaved(in: queue)
        let job = try XCTUnwrap(queue.jobs.first)
        XCTAssertEqual(job.notionExportStatus, .failed, "test premise")

        await exporter.setOffline(false)
        let sent = await queue.retryNotionExport(id: job.id)

        XCTAssertFalse(sent)
        XCTAssertFalse(job.hasRetryableNotionBackup)
        let exports = await exporter.exports
        XCTAssertEqual(exports.count, 0)
    }

    /// Notes that could be saved nowhere else are not held back.
    func testNotesThatAreNowhereElseAreSentAllTheSame() async throws {
        let queue = makeQueue(
            generator: firstAnswer(), snapshotWriter: cannotSaveTheStart(until: Flag()), notion: ready,
        )
        try await finishWithNotesThatCannotBeSaved(in: queue)

        let exports = await exporter.exports
        XCTAssertEqual(exports.count, 1)
    }

    /// The client makes a new page when the known one is gone.
    func testAKnownPageDoesNotSkipTheWait() async throws {
        let queue = makeQueue(
            generator: firstAnswer(), snapshotWriter: cannotSaveTheStart(until: Flag()), notion: ready,
        )
        var job = PipelineJob(meetingTitle: "Sync", appName: "Teams", mixPath: nil, appPath: nil, micPath: nil, micDelay: 0)
        job.state = .generatingProtocol
        job.recordNotionPage(NotionPageResult(pageID: "page-1"), databaseID: "database-1")
        queue.insertJobForTesting(job)

        try await queue.generateProtocol(jobID: job.id, transcript: "[Speaker A] Hello", title: "Sync", protocolsDir: dir)
        queue.updateJobState(id: job.id, to: .done)
        await queue.awaitNotionExports()

        let exports = await exporter.exports
        XCTAssertEqual(exports.count, 0)
        XCTAssertEqual(queue.jobs.first?.hasRetryableNotionBackup, true)
    }

    /// A page made while the saved job does not say so would be made again.
    func testAnExportWhoseStartIsNotSavedWaitsForRetry() async throws {
        let diskHasRoom = Flag()
        let queue = makeQueue(
            generator: firstAnswer(), snapshotWriter: cannotSaveTheStart(until: diskHasRoom), notion: ready,
        )
        try enqueueMeeting(in: queue)
        await queue.awaitProcessing()
        await queue.awaitNotionExports()

        var exports = await exporter.exports
        XCTAssertEqual(exports.count, 0)
        let job = try XCTUnwrap(queue.jobs.first)
        XCTAssertEqual(job.warnings, ["Notion export failed (its start could not be saved); saved locally as backup"])
        XCTAssertNil(job.notesAwaitExport)

        diskHasRoom.set()
        let sent = await queue.retryNotionExport(id: job.id)
        XCTAssertTrue(sent)
        exports = await exporter.exports
        XCTAssertEqual(exports.count, 1)
    }

    /// The next launch asks for the token as well, and can end there too.
    func testASecondQuitWhileTheTokenIsReadChangesNothing() async throws {
        let (first, again) = (AsyncGate(), AsyncGate())
        let queue = makeQueue(generator: firstAnswer(), notion: waiting(on: first))
        try await quitWhileAsking(queue, first) { try enqueueMeeting(in: queue) }
        let second = makeQueue(generator: MockProtocolGen(), notion: waiting(on: again))
        try await quitWhileAsking(second, again) { second.loadSnapshot() }
        let third = MockProtocolGen()
        let relaunched = makeQueue(generator: third) { [isReady] in isReady }

        relaunched.loadSnapshot()
        await relaunched.awaitProcessing()

        XCTAssertEqual((relaunched.engine as? MockEngine)?.transcribeCallCount, 0, "run again from the audio")
        try await assertOnlyTheExportIsOwed(by: relaunched, generator: third)
    }

    func testARetryOfTheNotesKeepsThemToo() async throws {
        let gate = AsyncGate()
        let failing = firstAnswer()
        failing.shouldThrow = true
        let asksForToken = Flag()
        let queue = makeQueue(generator: failing) { [isReady] in
            guard asksForToken.isSet else { return .disabled }
            await gate.wait()
            return isReady
        }
        try enqueueMeeting(in: queue)
        await queue.awaitProcessing()
        let id = try XCTUnwrap(queue.jobs.first?.id)
        failing.shouldThrow = false
        asksForToken.set()
        try await quitWhileAsking(queue, gate) { XCTAssertTrue(queue.retryMeetingNotes(id: id), "test premise") }
        let second = MockProtocolGen()
        let relaunched = makeQueue(generator: second) { [isReady] in isReady }

        relaunched.loadSnapshot()
        await relaunched.awaitProcessing()

        XCTAssertNil(relaunched.jobs.first?.notesFailure)
        try await assertOnlyTheExportIsOwed(by: relaunched, generator: second)
    }

    /// Cancelled while the next launch asks: gone, and not finished after that.
    func testAMeetingCancelledWhileTheTokenIsReadIsNotFinished() async throws {
        let (first, again) = (AsyncGate(), AsyncGate())
        let queue = makeQueue(generator: firstAnswer(), notion: waiting(on: first))
        try await quitWhileAsking(queue, first) { try enqueueMeeting(in: queue) }
        let relaunched = makeQueue(generator: MockProtocolGen(), notion: waiting(on: again))
        relaunched.loadSnapshot()
        await waitFor { await again.hasWaiter }
        let id = try XCTUnwrap(relaunched.jobs.first?.id)

        relaunched.cancelJob(id: id)
        await again.open()
        await relaunched.awaitProcessing()

        XCTAssertEqual(relaunched.jobs.map(\.id), [], "test premise: cancelled")
        let log = try String(contentsOf: dir.appendingPathComponent("pipeline_log.jsonl"), encoding: .utf8)
        XCTAssertFalse(log.contains("finished_after_restore"))
        let exports = await exporter.exports
        XCTAssertEqual(exports.count, 0)
    }

    /// Nobody asked for an export: the notes are all there is to it.
    func testWithoutAnExportTheMeetingIsJustDone() async throws {
        let gate = AsyncGate()
        let queue = makeQueue(generator: firstAnswer()) {
            await gate.wait()
            return .disabled
        }
        try await quitWhileAsking(queue, gate) { try enqueueMeeting(in: queue) }
        let second = MockProtocolGen()
        let relaunched = makeQueue(generator: second) { .disabled }

        relaunched.loadSnapshot()
        await relaunched.awaitProcessing()

        let job = try XCTUnwrap(relaunched.jobs.first)
        XCTAssertEqual(job.state, .done)
        XCTAssertFalse(second.generateCalled)
        XCTAssertNil(job.notionExportStatus)
        XCTAssertEqual(job.warnings, [])
    }
}

// MARK: - With voices left out

extension NotesSavedBeforeCredentialsTests {
    /// Quits at the token after an answer that leaves the radio out, and
    /// launches while the drive with the files is away.
    private func launchWithTheDriveAway(
        _ meeting: LeaveVoiceOutFixture, earlierExport: NotionExportStatus? = nil, marked: Bool = true,
        whileAway change: (URL) throws -> Void = { _ in },
    ) async throws -> PipelineQueue {
        let gate = AsyncGate()
        let queue = meeting.makeQueue(notion: waiting(on: gate))
        let job = try await meeting.waitingJob(in: queue)
        let answer = try meeting.answer(leavingOut: [LeaveVoiceOutFixture.radio], of: job, in: queue)
        try await quitWhileAsking(queue, gate) { queue.completeSpeakerNaming(jobID: job.id, result: answer) }
        if let earlierExport {
            var saved = try XCTUnwrap(PipelineSnapshot.load(from: meeting.log)?.first)
            saved.beginNotionExport(speakerNames: ["Earlier"])
            if earlierExport == .failed { saved.finishNotionExport(succeeded: false) }
            if !marked { saved.notesAwaitExport = nil }
            try PipelineSnapshot.save([saved], to: meeting.log)
        }
        let away = meeting.root.appendingPathComponent("away")
        try FileManager.default.moveItem(at: meeting.output, to: away)
        let relaunched = meeting.makeQueue(notion: ready)
        relaunched.loadSnapshot()
        await relaunched.awaitProcessing()
        XCTAssertEqual(relaunched.jobs.first?.error, LeaveOutFailure.finishedTranscriptUnreadable.rawValue, "test premise")
        try change(away)
        try? FileManager.default.removeItem(at: meeting.output)
        try FileManager.default.moveItem(at: away, to: meeting.output)
        return relaunched
    }

    func testRetryOnceTheDriveIsBackSendsTheOwedExport() async throws {
        let meeting = try LeaveVoiceOutFixture(root: dir)
        let relaunched = try await launchWithTheDriveAway(meeting)
        meeting.generator.generateCalled = false

        XCTAssertTrue(try relaunched.retryJob(id: XCTUnwrap(relaunched.jobs.first?.id)))
        await relaunched.awaitProcessing()
        await relaunched.awaitNotionExports()

        XCTAssertFalse(meeting.generator.generateCalled)
        let job = try XCTUnwrap(relaunched.jobs.first)
        XCTAssertEqual(job.notionExportStatus, .completed)
        XCTAssertNil(job.notesAwaitExport)
        let exports = await exporter.exports
        XCTAssertEqual(exports.count, 1)
    }

    func testRetryAfterAnEarlierFailedExportSendsTheNotesThatAreThere() async throws {
        let meeting = try LeaveVoiceOutFixture(root: dir)
        let relaunched = try await launchWithTheDriveAway(meeting, earlierExport: .failed)
        meeting.generator.generateCalled = false

        XCTAssertTrue(try relaunched.retryJob(id: XCTUnwrap(relaunched.jobs.first?.id)))
        await relaunched.awaitProcessing()
        await relaunched.awaitNotionExports()

        XCTAssertFalse(meeting.generator.generateCalled, "the notes were made again")
        XCTAssertEqual(relaunched.jobs.first?.notionExportStatus, .completed)
        let exports = await exporter.exports
        XCTAssertEqual(exports.count, 1)
    }

    /// Without the mark the notes there are from before the voices were left out.
    func testRetryAfterAnEarlierFailedExportMakesNotesThatAreNotMarked() async throws {
        let meeting = try LeaveVoiceOutFixture(root: dir)
        let relaunched = try await launchWithTheDriveAway(meeting, earlierExport: .failed, marked: false)
        meeting.generator.generateCalled = false

        XCTAssertTrue(try relaunched.retryJob(id: XCTUnwrap(relaunched.jobs.first?.id)))
        await relaunched.awaitProcessing()

        XCTAssertTrue(meeting.generator.generateCalled)
    }

    /// An export that was running may have made its page, also here.
    func testRetryAfterAnEarlierRunningExportSendsNothingByItself() async throws {
        let meeting = try LeaveVoiceOutFixture(root: dir)
        let relaunched = try await launchWithTheDriveAway(meeting, earlierExport: .inProgress)
        meeting.generator.generateCalled = false

        XCTAssertTrue(try relaunched.retryJob(id: XCTUnwrap(relaunched.jobs.first?.id)))
        await relaunched.awaitProcessing()
        await relaunched.awaitNotionExports()

        XCTAssertFalse(meeting.generator.generateCalled, "the notes were made again")
        XCTAssertEqual(relaunched.jobs.first?.hasRetryableNotionBackup, true)
        let exports = await exporter.exports
        XCTAssertEqual(exports.count, 0)
    }

    /// Back without the notes: new ones are made, which are owed nothing yet.
    func testTheMarkDoesNotOutliveItsNotes() async throws {
        let meeting = try LeaveVoiceOutFixture(root: dir)
        let relaunched = try await launchWithTheDriveAway(meeting) { away in
            let notes = away.appendingPathComponent("protocols")
            for file in try FileManager.default.contentsOfDirectory(at: notes, includingPropertiesForKeys: nil) where file.pathExtension == "md" {
                try FileManager.default.removeItem(at: file)
            }
        }
        var marked: [Bool] = []
        meeting.generator.onGenerate = { marked.append(relaunched.jobs.first?.notesAwaitExport == true) }
        XCTAssertEqual(relaunched.jobs.first?.notesAwaitExport, true, "test premise")

        XCTAssertTrue(try relaunched.retryJob(id: XCTUnwrap(relaunched.jobs.first?.id)))
        await relaunched.awaitProcessing()
        await relaunched.awaitNotionExports()

        XCTAssertEqual(marked, [false])
        XCTAssertEqual(relaunched.jobs.first?.notionExportStatus, .completed)
    }
}
