@testable import Audio
@testable import MeetingTranscriber
@testable import Pipeline
@testable import SpeechProcessing
import XCTest

/// A file the automation API received belongs to the job made from its upload
/// ID (`PipelineJob.uploadID`): the queue deletes it once the job no longer
/// reads it, keeps it out of the processed-recordings ledger, and offers no
/// Retry. A job without an upload ID owns nothing, wherever its file sits.
///
/// Temp-dir cleanup is registered via `makeTempDirectory`'s `addTeardownBlock`.
@MainActor
// swiftlint:disable:next attributes balanced_xctest_lifecycle
final class UploadedAudioCleanupTests: XCTestCase {
    // swiftlint:disable implicitly_unwrapped_optional
    private var tmpDir: URL!
    private var uploadsDir: URL!
    // swiftlint:enable implicitly_unwrapped_optional

    override func setUp() async throws {
        try await super.setUp()
        tmpDir = try makeTempDirectory(prefix: "uploaded_audio_cleanup")
        uploadsDir = tmpDir.appendingPathComponent("uploads", isDirectory: true)
        try FileManager.default.createDirectory(at: uploadsDir, withIntermediateDirectories: true)
    }

    private func makeQueue(
        engine: MockEngine = MockEngine(),
        diarization: MockDiarization? = nil,
        inFlightRuns: InFlightRunRegistry? = nil,
        terminalJobStore: TerminalJobStore? = nil,
    ) -> PipelineQueue {
        PipelineQueue(
            engine: engine,
            diarizationFactory: { diarization ?? MockDiarization() },
            protocolGeneratorFactory: { MockProtocolGen() },
            outputDir: tmpDir.appendingPathComponent("output", isDirectory: true),
            logDir: tmpDir,
            diarizeEnabled: diarization != nil,
            terminalJobStore: terminalJobStore,
            inFlightRuns: inFlightRuns ?? InFlightRunRegistry(),
        )
    }

    private static func speakingEngine() -> MockEngine {
        let engine = MockEngine()
        engine.segmentsToReturn = [TimestampedSegment(start: 0, end: 5, text: "Hello")]
        return engine
    }

    private static func failingEngine() -> MockEngine {
        let engine = speakingEngine()
        engine.shouldThrow = true
        return engine
    }

    /// One speaker with an embedding and no auto-name, so the job parks for
    /// names instead of finishing.
    private static func parkingDiarization() -> MockDiarization {
        let diarization = MockDiarization()
        diarization.resultToReturn = DiarizationResult(
            segments: [.init(start: 0, end: 5, speaker: "SPEAKER_0")],
            speakingTimes: ["SPEAKER_0": 5],
            autoNames: [:],
            embeddings: ["SPEAKER_0": [1, 0, 0]],
        )
        return diarization
    }

    /// A decodable WAV in the uploads folder, named the way the upload route
    /// names one.
    private func upload() throws -> URL {
        let made = try createTestAudioFile(in: uploadsDir)
        let named = uploadsDir
            .appendingPathComponent("\(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()).wav")
        try FileManager.default.moveItem(at: made, to: named)
        return named
    }

    /// The upload ID a stored file carries in its name.
    private static func id(of file: URL) -> String {
        file.deletingPathExtension().lastPathComponent
    }

    /// A job made from an upload: it owns `file`.
    private func job(for file: URL) -> PipelineJob {
        PipelineJob(
            meetingTitle: "Upload", appName: "File", mixPath: file, appPath: nil, micPath: nil, micDelay: 0,
            uploadID: Self.id(of: file),
        )
    }

    /// A job imported by path: it owns nothing.
    private func pathJob(for file: URL) -> PipelineJob {
        PipelineJob(meetingTitle: "Import", appName: "File", mixPath: file, appPath: nil, micPath: nil, micDelay: 0)
    }

    private func run(_ job: PipelineJob, on queue: PipelineQueue) async -> JobState? {
        queue.enqueue(job)
        await queue.awaitProcessing()
        return queue.jobs.first { $0.id == job.id }?.state
    }

    private func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    private func ledger(of queue: PipelineQueue) -> Set<String> {
        queue.processedLedger.load()
    }

    // MARK: - The job's own end

    func testAnUploadIsDeletedWhenItsJobIsDoneAndStaysOutOfTheLedger() async throws {
        let file = try upload()
        let queue = makeQueue(engine: Self.speakingEngine())

        let state = await run(job(for: file), on: queue)

        XCTAssertEqual(state, .done, "test premise: the job finished")
        XCTAssertFalse(exists(file), "a finished upload job left its file behind")
        XCTAssertFalse(ledger(of: queue).contains(file.standardizedFileURL.path))
    }

    /// The failure comes from the job's own run, entered through
    /// `processNext`, so the job's own claim is still open when it reports
    /// `.error`: that claim must not keep the file.
    func testAnUploadIsDeletedWhenItsJobFailsAndNoRetryIsOffered() async throws {
        let file = try upload()
        let queue = makeQueue(engine: Self.failingEngine())
        let job = job(for: file)

        let state = await run(job, on: queue)

        XCTAssertEqual(state, .error, "test premise: the job failed")
        XCTAssertFalse(exists(file), "a failed upload job kept its file")
        XCTAssertFalse(ledger(of: queue).contains(file.standardizedFileURL.path))
        XCTAssertFalse(queue.canRetryJob(id: job.id), "Retry offered for a file that was deleted")
    }

    /// Parked for names, the job reads only the sidecars stage 3 wrote; the
    /// file goes, and the job still completes naming afterwards.
    func testAnUploadIsDeletedWhenItsJobParksForNamesAndNamingStillCompletes() async throws {
        let file = try upload()
        let queue = makeQueue(engine: Self.speakingEngine(), diarization: Self.parkingDiarization())
        let job = job(for: file)

        let state = await run(job, on: queue)

        XCTAssertEqual(state, .speakerNamingPending, "test premise: the job parked for names")
        XCTAssertFalse(exists(file), "a job parked for names kept its upload")

        XCTAssertNil(queue.completeSpeakerNaming(jobID: job.id, result: .skipped))
        await waitFor(queue.jobs.first { $0.id == job.id }?.state == .done, timeout: .seconds(10))
        XCTAssertEqual(queue.jobs.first { $0.id == job.id }?.state, .done, "naming did not complete without the upload")
        XCTAssertFalse(ledger(of: queue).contains(file.standardizedFileURL.path))
    }

    func testAnUploadIsDeletedWhenItsJobIsCancelled() throws {
        let file = try upload()
        let queue = makeQueue()
        let id = queue.insertJobForTesting(mixPath: file, state: .waiting, uploadID: Self.id(of: file))

        queue.cancelJob(id: id)

        XCTAssertFalse(exists(file), "a cancelled upload job kept its file")
        XCTAssertFalse(ledger(of: queue).contains(file.standardizedFileURL.path))
    }

    func testAnUploadIsDeletedWhenItsJobIsRemoved() throws {
        let file = try upload()
        let queue = makeQueue()
        let id = queue.insertJobForTesting(mixPath: file, state: .error, error: "Failed", uploadID: Self.id(of: file))

        queue.removeJob(id: id)

        XCTAssertFalse(exists(file), "a dismissed upload job kept its file")
        XCTAssertFalse(ledger(of: queue).contains(file.standardizedFileURL.path))
    }

    // MARK: - The other direction

    /// The same runs on a job imported by path: the user's file stays, is in
    /// the ledger, and a failed job offers Retry, even though the file sits in
    /// the uploads folder with an upload's name.
    func testAPathJobIsKeptLedgeredAndRetryableWhereverItsFileSits() async throws {
        let file = try upload()
        let queue = makeQueue(engine: Self.failingEngine())
        let failed = pathJob(for: file)

        let state = await run(failed, on: queue)

        XCTAssertEqual(state, .error, "test premise: the job failed")
        XCTAssertTrue(exists(file), "a path job deleted its file")
        XCTAssertTrue(ledger(of: queue).contains(file.standardizedFileURL.path))
        XCTAssertTrue(queue.canRetryJob(id: failed.id))
    }

    func testAPathJobKeepsItsFileWhenDoneOrRemoved() async throws {
        let file = try upload()
        let queue = makeQueue(engine: Self.speakingEngine())

        let state = await run(pathJob(for: file), on: queue)
        let removed = queue.insertJobForTesting(mixPath: file, state: .error, error: "Failed")
        queue.removeJob(id: removed)

        XCTAssertEqual(state, .done)
        XCTAssertTrue(exists(file), "a path job deleted its file")
        XCTAssertTrue(ledger(of: queue).contains(file.standardizedFileURL.path))
    }

    // MARK: - Another reader of the same file

    /// Two jobs on one upload in one queue: the first to finish leaves the
    /// file for the one still waiting, and the second deletes it.
    func testAnUploadIsKeptWhileAnotherJobOfTheQueueStillReadsIt() async throws {
        let file = try upload()
        let queue = makeQueue(engine: Self.speakingEngine())
        let first = job(for: file)
        let second = job(for: file)
        // Read when the second job starts, after the first one's `.done`
        // already ran its cleanup.
        var secondStarted = false
        var existedWhenSecondStarted = false
        var firstStateThen: JobState?
        queue.onJobStateChange = { [weak queue] changed, _, newState in
            guard changed.id == second.id, newState == .transcribing else { return }
            secondStarted = true
            existedWhenSecondStarted = FileManager.default.fileExists(atPath: file.path)
            firstStateThen = queue?.jobs.first { $0.id == first.id }?.state
        }
        queue.enqueue(first)
        queue.enqueue(second)

        await queue.awaitProcessing()

        XCTAssertTrue(secondStarted, "test premise: the second job ran")
        XCTAssertEqual(firstStateThen, .done, "test premise: the first job finished before the second started")
        XCTAssertTrue(existedWhenSecondStarted, "deleted the upload a waiting job still reads")
        XCTAssertEqual(queue.jobs.first { $0.id == second.id }?.state, .done)
        XCTAssertFalse(exists(file), "the last reader left the upload behind")
    }

    /// A run elsewhere in the process holds the file (another queue sharing
    /// the registry). This queue's copy is refused as a duplicate and ends in
    /// `.error`; the file stays for the run that holds it.
    func testADuplicateRefusedForAClaimElsewhereLeavesTheUpload() async throws {
        let file = try upload()
        let registry = InFlightRunRegistry()
        XCTAssertEqual(registry.begin(jobID: UUID(), mixPath: file), .claimed, "test premise: the claim was free")
        let queue = makeQueue(engine: Self.speakingEngine(), inFlightRuns: registry)

        let state = await run(job(for: file), on: queue)

        XCTAssertEqual(state, .error, "test premise: the duplicate was refused")
        XCTAssertTrue(exists(file), "the duplicate deleted the file another run reads")
    }

    /// A copy of a job whose ID another queue is running: removing the copy
    /// here must not take the file from that run.
    func testRemovingACopyWhoseJobIDRunsElsewhereLeavesTheUpload() throws {
        let file = try upload()
        let registry = InFlightRunRegistry()
        let copy = job(for: file)
        XCTAssertEqual(registry.begin(jobID: copy.id, mixPath: nil), .claimed, "test premise: the claim was free")
        let queue = makeQueue(inFlightRuns: registry)
        queue.insertJobForTesting(copy)

        queue.removeJob(id: copy.id)

        XCTAssertTrue(exists(file), "removing a copy deleted the file its running original reads")
    }

    /// A job parked for names reads only its sidecars, so it does not keep
    /// another job's upload: the one that finishes deletes it.
    func testAJobParkedForNamesDoesNotKeepTheUpload() async throws {
        let file = try upload()
        let queue = makeQueue(engine: Self.speakingEngine())
        queue.insertJobForTesting(mixPath: file, state: .speakerNamingPending, uploadID: Self.id(of: file))

        let state = await run(job(for: file), on: queue)

        XCTAssertEqual(state, .done, "test premise: the other job finished")
        XCTAssertFalse(exists(file), "a job parked for names kept the upload of a finished job")
    }

    // MARK: - Paths into the uploads folder

    /// A path import can name the folder itself (`<uploads>/.`, or a
    /// subfolder followed by `..`), a subfolder, or a stored upload. A job
    /// imported by path owns none of them, so it deletes nothing when it
    /// ends, and the folder and the uploads in it stay.
    func testAPathIntoTheUploadsFolderDeletesNothing() async throws {
        let other = try upload()
        let sub = uploadsDir.appendingPathComponent("sub", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        for spelling in ["/.", "/sub/..", "/sub", "/" + other.lastPathComponent] {
            let queue = makeQueue(engine: Self.failingEngine())
            let state = await run(pathJob(for: URL(fileURLWithPath: uploadsDir.path + spelling)), on: queue)

            XCTAssertEqual(state, .error, "test premise: the job on \(spelling) ended")
            XCTAssertTrue(exists(uploadsDir), "a job on <uploads>\(spelling) deleted the uploads folder")
            XCTAssertTrue(exists(other), "a job on <uploads>\(spelling) deleted another upload")
            XCTAssertTrue(exists(sub), "a job on <uploads>\(spelling) deleted a subfolder")
        }
    }

    // MARK: - Restore

    /// A snapshot written before jobs carried their upload: the restored job
    /// owns nothing, so finishing or failing it deletes no file, wherever the
    /// file sits.
    func testAJobFromAnOldSnapshotDeletesNothing() async throws {
        let file = try upload()
        var saved = PipelineJob(meetingTitle: "Old", appName: "File", mixPath: file, appPath: nil, micPath: nil, micDelay: 0)
        saved.state = .transcribing
        let data = try JSONEncoder().encode(saved)
        let keys = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any]).keys
        XCTAssertFalse(keys.contains("uploadID"), "test premise: the saved job carries no upload key")
        try PipelineSnapshot.save([saved], to: tmpDir)
        let queue = makeQueue(engine: Self.failingEngine())

        queue.loadSnapshot()
        XCTAssertEqual(queue.jobs.first { $0.id == saved.id }?.state, .waiting, "test premise: the job was restored")
        queue.triggerProcessing()
        await queue.awaitProcessing()

        XCTAssertEqual(queue.jobs.first { $0.id == saved.id }?.state, .error, "test premise: the restored job ran and failed")
        XCTAssertTrue(exists(file), "a job restored from an old snapshot deleted its file")
    }

    private func failedUploadJob(
        store: TerminalJobStore,
    ) async throws -> (queue: PipelineQueue, id: UUID, error: String, record: JobStatusDTO) {
        let file = try upload()
        let queue = makeQueue(engine: Self.failingEngine(), terminalJobStore: store)
        let failed = job(for: file)
        let state = await run(failed, on: queue)
        XCTAssertEqual(state, .error, "test premise: the job failed")
        XCTAssertFalse(exists(file), "test premise: its upload was deleted")
        let error = try XCTUnwrap(queue.jobs.first { $0.id == failed.id }?.error, "test premise: the failure has a reason")
        let record = try XCTUnwrap(store.lookup(jobID: failed.id), "test premise: the failure was recorded")
        return (queue, failed.id, error, record)
    }

    private func terminalStore() -> TerminalJobStore {
        TerminalJobStore(path: tmpDir.appendingPathComponent("terminal_jobs.json"))
    }

    /// A failed upload job deleted its file on purpose; a queue rebuild must
    /// not read that as missing audio: the job stays with its own error and
    /// its finished-job record as they were.
    func testAFailedUploadJobSurvivesAQueueRebuild() async throws {
        let store = terminalStore()
        let (queue, id, error, record) = try await failedUploadJob(store: store)
        let next = makeQueue(terminalJobStore: store)

        next.adoptJobs(of: queue)

        XCTAssertEqual(next.jobs.map(\.id), [id], "a rebuild dropped the failed upload job")
        XCTAssertEqual(next.jobs.first?.error, error, "a rebuild replaced the job's own error")
        XCTAssertEqual(store.lookup(jobID: id), record, "a rebuild rewrote the finished-job record")
    }

    func testAFailedUploadJobSurvivesARelaunch() async throws {
        let store = terminalStore()
        let (queue, id, error, record) = try await failedUploadJob(store: store)
        await queue.awaitSnapshotFlush()
        let next = makeQueue(terminalJobStore: store)

        next.loadSnapshot()

        XCTAssertEqual(next.jobs.map(\.id), [id], "a relaunch dropped the failed upload job")
        XCTAssertEqual(next.jobs.first?.error, error, "a relaunch replaced the job's own error")
        XCTAssertEqual(store.lookup(jobID: id), record, "a relaunch rewrote the finished-job record")
    }

    /// An upload job the restore would run again from its audio, whose
    /// upload is already gone (deleted when it parked for names, before a
    /// re-diarization or a confirm the quit interrupted), cannot run. It ends
    /// in `.error` with that reason and a finished-job record, so a client
    /// polling it reads why instead of a 404. A path job without its audio is
    /// still dropped, as before.
    func testARestoredUploadJobWhoseFileIsGoneEndsInError() throws {
        let gone = uploadsDir.appendingPathComponent(String(repeating: "f", count: 32) + ".wav")
        var lost = job(for: gone)
        lost.state = .diarizing
        var pathJob = pathJob(for: tmpDir.appendingPathComponent("gone.wav"))
        pathJob.state = .transcribing
        try PipelineSnapshot.save([lost, pathJob], to: tmpDir)
        let store = TerminalJobStore(path: tmpDir.appendingPathComponent("terminal_jobs.json"))
        let queue = makeQueue(terminalJobStore: store)

        queue.loadSnapshot()

        XCTAssertEqual(queue.jobs.map(\.id), [lost.id], "the path job without its audio was kept, or the upload job dropped")
        XCTAssertEqual(queue.jobs.first?.state, .error)
        XCTAssertEqual(queue.jobs.first?.error, PipelineQueue.uploadGoneOnRestore)
        XCTAssertEqual(store.lookup(jobID: lost.id)?.state, .error, "no finished-job record for the lost upload job")
    }

    /// The restore ends the job without `updateJobState`, so it has to record
    /// the finish time itself: without one the job is listed by
    /// `GET /v1/jobs` behind every dated one, as if it had ended long ago.
    func testARestoredUploadJobWhoseFileIsGoneRecordsItsFinishTime() async throws {
        let gone = uploadsDir.appendingPathComponent(String(repeating: "f", count: 32) + ".wav")
        var lost = job(for: gone)
        lost.state = .diarizing
        try PipelineSnapshot.save([lost], to: tmpDir)
        let store = terminalStore()
        let queue = makeQueue(terminalJobStore: store)
        let format = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        let before = Date()

        queue.loadSnapshot()

        let finishedAt = try XCTUnwrap(queue.jobs.first?.finishedAt, "the lost upload job has no finish time")
        XCTAssertEqual(try format.parse(finishedAt).timeIntervalSince(before), 0, accuracy: 60)
        XCTAssertEqual(store.lookup(jobID: lost.id)?.finishedAt, finishedAt, "the finished-job record has another time")

        await queue.awaitSnapshotFlush()
        let next = makeQueue(terminalJobStore: store)
        next.loadSnapshot()
        XCTAssertEqual(next.jobs.first?.finishedAt, finishedAt, "a relaunch lost or moved the finish time")
    }

    /// The same through a queue rebuild.
    func testAnAdoptedUploadJobWhoseFileIsGoneEndsInError() {
        let gone = uploadsDir.appendingPathComponent(String(repeating: "f", count: 32) + ".wav")
        let queue = makeQueue()
        queue.insertJobForTesting(mixPath: gone, state: .waiting, uploadID: Self.id(of: gone))
        let next = makeQueue()

        next.adoptJobs(of: queue)

        XCTAssertEqual(next.jobs.first?.state, .error)
        XCTAssertNotNil(next.jobs.first?.finishedAt)
        XCTAssertEqual(next.jobs.first?.error, PipelineQueue.uploadGoneOnRestore)
    }

    /// Or the next launch would find it waiting and end it once more.
    func testAnUploadJobEndedByARebuildIsSavedAsEnded() async throws {
        let gone = uploadsDir.appendingPathComponent(String(repeating: "f", count: 32) + ".wav")
        let waiting = job(for: gone)
        try PipelineSnapshot.save([waiting], to: tmpDir)
        let queue = makeQueue()
        queue.insertJobForTesting(mixPath: gone, state: .waiting, uploadID: Self.id(of: gone))
        let next = makeQueue()

        next.adoptJobs(of: queue)
        await next.awaitSnapshotFlush()

        XCTAssertEqual(try PipelineSnapshotStore.latestJobs(in: tmpDir)?.map(\.state), [.error])
    }

    /// Its upload was deleted when it parked for names. A quit during the late
    /// confirm left only the notes to make, and they need the transcript alone.
    func testAnAdoptedUploadJobThatOwesOnlyItsNotesMakesThem() async throws {
        let transcript = tmpDir.appendingPathComponent("saved.txt")
        try "[00:00] Speaker A: Hello".write(to: transcript, atomically: true, encoding: .utf8)
        var interrupted = job(for: uploadsDir.appendingPathComponent(String(repeating: "f", count: 32) + ".wav"))
        interrupted.state = .generatingProtocol
        interrupted.transcriptPath = transcript
        interrupted.namingSlug = "saved"
        try PipelineSnapshot.save([interrupted], to: tmpDir)
        let queue = makeQueue()
        let (held, release) = AsyncStream.makeStream(of: Void.self)
        defer { release.finish() }
        queue.beforeNextJob = { Task { for await _ in held {} } }
        queue.loadSnapshot()
        XCTAssertEqual(queue.jobs.map(\.state), [.waiting], "test premise")
        let next = makeQueue()

        next.adoptJobs(of: queue)
        queue.retire()

        XCTAssertEqual(next.jobs.first?.state, .waiting, next.jobs.first?.error ?? "")
        await next.awaitProcessing()
        XCTAssertEqual(next.jobs.first?.state, .done, next.jobs.first?.error ?? "")
        XCTAssertNotNil(next.jobs.first?.protocolPath)
    }

    // MARK: - Relocation

    /// Characterisation, green before and after: stage 3 never moves an
    /// upload into the output folder, so the queue is the only thing that
    /// ever deletes it.
    func testRelocationLeavesAnUploadInPlace() throws {
        let file = try upload()
        let action = AudioPersistencePolicy.action(
            source: file, stagingDir: tmpDir.appendingPathComponent("staging"),
            destinationDir: tmpDir.appendingPathComponent("output/recordings"),
        )
        XCTAssertEqual(action, .leaveInPlace)
    }
}
