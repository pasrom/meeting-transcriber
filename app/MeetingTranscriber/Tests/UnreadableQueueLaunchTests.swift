@testable import Audio
@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline
@testable import SpeechProcessing
import XCTest

/// A launch that finds a saved queue it cannot read in full: the rest is
/// restored, the user hears about it once, and the files of the jobs that
/// cannot be read stay where they are.
@MainActor
final class UnreadableQueueLaunchTests: XCTestCase {
    // swiftlint:disable implicitly_unwrapped_optional
    private var tmpDir: URL!
    private var settings: AppSettings!
    private var notifier: RecordingNotifier!
    // swiftlint:enable implicitly_unwrapped_optional

    override func setUp() async throws {
        try await super.setUp()
        tmpDir = try makeTempDirectory(prefix: "unreadable_queue_launch")
        notifier = RecordingNotifier()
        let suite = "UnreadableQueueLaunchTests-\(getpid())-\(UUID().uuidString)"
        settings = try AppSettings(
            defaults: XCTUnwrap(DefaultsSuite.open(suite)),
            defaultOutputDir: tmpDir.appendingPathComponent("output", isDirectory: true),
        )
        addTeardownBlock { DefaultsSuite.remove(suite) }
    }

    override func tearDown() async throws {
        if let tmpDir { try? FileManager.default.removeItem(at: tmpDir) }
        try await super.tearDown()
    }

    func testTheOtherJobsComeBackAndTheUserIsToldOnce() async throws {
        let failed = failedJob("Sync")
        try save([failed], unreadable: "/rec/budget.wav")

        let first = makeController()
        first.restoreSavedJobsAtLaunch()
        await first.queue.awaitSnapshotFlush()

        XCTAssertEqual(first.queue.jobs.map(\.id), [failed.id])
        XCTAssertEqual(notifier.calls.map(\.title), ["Saved meetings could not be read"])
        let body = try XCTUnwrap(notifier.calls.first?.body)
        XCTAssertTrue(try body.contains("1 meeting") && body.contains(XCTUnwrap(copies().first)), body)

        await first.volumeWasMounted()
        let second = makeController()
        second.restoreSavedJobsAtLaunch()

        XCTAssertEqual(second.queue.jobs.map(\.id), [failed.id])
        XCTAssertEqual(notifier.calls.count, 1, "told again about the same job")
        XCTAssertEqual(try copies().count, 1)
    }

    /// Something saved before the launch asked, an API call say, and the copy
    /// was made then.
    func testTheUserIsToldOnceAlsoWhenASaveCameFirst() throws {
        try save([], unreadable: "/rec/budget.wav")
        try PipelineSnapshot.save([], to: tmpDir)
        XCTAssertEqual(try copies().count, 1, "test premise")

        makeController().restoreSavedJobsAtLaunch()
        makeController().restoreSavedJobsAtLaunch()

        XCTAssertEqual(notifier.calls.map(\.title), ["Saved meetings could not be read"])
    }

    func testTheMessageCountsTheMeetings() {
        let one = PipelineController.unreadableQueueMessage(count: 1, copy: "copy")
        let two = PipelineController.unreadableQueueMessage(count: 2, copy: "copy")
        XCTAssertTrue(one.hasPrefix("1 meeting in ") && one.contains("saved it."), one)
        XCTAssertTrue(two.hasPrefix("2 meetings in ") && two.contains("saved them."), two)
    }

    /// Nothing to restore, so no queue is built that could say it.
    func testAFileThatIsNoJobListIsReportedToo() throws {
        try Data("{{not valid json".utf8).write(to: snapshot)

        makeController().restoreSavedJobsAtLaunch()
        makeController().restoreSavedJobsAtLaunch()

        XCTAssertEqual(notifier.calls.map(\.title), ["Saved meetings could not be read"])
        XCTAssertEqual(try copies().count, 1)
    }

    func testAFileThatCannotBeOpenedIsReportedOnceAndNotOnEveryMount() async throws {
        try save([failedJob("Sync")], unreadable: nil)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: snapshot.path)

        let pc = makeController()
        pc.restoreSavedJobsAtLaunch()
        await pc.volumeWasMounted()

        XCTAssertEqual(notifier.calls.map(\.title), ["Saved meetings could not be opened"])
        XCTAssertEqual(try copies(), [])
    }

    func testAReadableQueueSaysNothing() throws {
        try save([failedJob("Sync")], unreadable: nil)

        makeController().restoreSavedJobsAtLaunch()

        XCTAssertEqual(notifier.calls.map(\.title), [])
        XCTAssertEqual(try copies(), [])
    }

    // MARK: - Files of a job that cannot be read

    /// Before a queue is built, in one that read the file, and in the one that
    /// takes over from that.
    func testItsRecordingStaysInStaging() async throws {
        let mix = try stageMix()
        leaveBehind(mix)
        try save([], unreadable: mix.path)

        await assertNothingMoves(mix)
    }

    /// Nobody knows then what a failed job in it keeps for Retry.
    func testNothingIsMovedWhileTheFileCannotBeOpened() async throws {
        let mix = try stageMix()
        leaveBehind(mix)
        try save([], unreadable: nil)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: snapshot.path)

        await assertNothingMoves(mix)
    }

    /// The meeting is processed now, as after a crash.
    func testItsUnprocessedRecordingIsTakenUpAsANewMeeting() async throws {
        let mix = try stageMix()
        try save([], unreadable: mix.path)
        let pc = makeController()
        pc.rebuild(recoversStagedRecordings: false)

        await pc.queue.recoverOrphanedRecordings(recordingsDir: mix.deletingLastPathComponent())

        XCTAssertEqual(pc.queue.jobs.map(\.mixPath?.lastPathComponent), [mix.lastPathComponent])
    }

    // MARK: - A job that can be read again

    /// Its recording was taken up as a new meeting meanwhile, which finished or
    /// was cancelled and could not be moved.
    func testAJobWhoseRecordingWasFinishedUnderAnotherNameIsNotRunAgain() throws {
        let mix = try stageMix()
        leaveBehind(mix)
        try save([waitingJob(mix)], unreadable: nil)
        let queue = makeIdleQueue()

        queue.loadSnapshot()

        XCTAssertEqual(queue.jobs.map(\.id), [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: mix.path))
    }

    /// Both lists hold the recording of such a job as well, under its own name.
    func testARetryThatAQuitInterruptedRunsAgain() throws {
        let mix = try stageMix()
        let job = waitingJob(mix)
        ProcessedRecordingsLedger(logDir: tmpDir).markProcessed(mixPath: mix)
        leaveBehind(mix, stem: job.artifactStem)
        try save([job], unreadable: nil)
        let queue = makeIdleQueue()

        queue.loadSnapshot()

        XCTAssertEqual(queue.jobs.map(\.id), [job.id])
    }

    func testItsRecordingIsHeldFromRetention() throws {
        let recording = tmpDir.appendingPathComponent("budget.wav")
        try save([], unreadable: recording.path)
        let pc = makeController()

        for _ in 1 ... 2 {
            pc.rebuild(recoversStagedRecordings: false)
            XCTAssertEqual(pc.queue.retentionExcludedPaths, [RecordingRetentionPolicy.pathKey(recording)])
        }
    }

    /// The recording is the other job's as long as that one is there.
    func testDismissingOneOfTwoJobsOnARecordingKeepsTheOtherAcrossAQuit() async throws {
        let mix = try stageMix()
        let (waiting, failed) = (waitingJob(mix), failedJob("Recovered", mix: mix))
        let queue = makeIdleQueue()
        [waiting, failed].forEach { queue.insertJobForTesting($0) }
        queue.removeJob(id: failed.id)
        await queue.awaitSnapshotFlush()

        let next = makeIdleQueue()
        next.loadSnapshot()

        XCTAssertEqual(next.jobs.map(\.id), [waiting.id])
    }

    // MARK: - While the saved jobs are unknown

    /// The first save replaces the damaged list by one that can be read, so a
    /// look at the file no longer says it.
    func testRetentionDeletesNothingInASessionThatCouldNotReadTheSavedJobs() async throws {
        settings.recordingRetentionEnabled = true
        settings.recordingRetentionDays = 0
        for (saved, survives) in [("{damaged", true), ("[]", false)] {
            try Data(saved.utf8).write(to: snapshot)
            let pc = makeController()
            let recording = try registerDueRecording(in: pc.recordingRetention.registry)

            for _ in 1 ... 2 {
                pc.rebuild(recoversStagedRecordings: false)
                await pc.sweepRetainedRecordings()
            }

            XCTAssertEqual(FileManager.default.fileExists(atPath: recording.path), survives, saved)
            if survives {
                XCTAssertNil(pc.recordingsDeleted(by: .init(enabled: true, days: 0)), "a count nobody can know")
                XCTAssertNil(pc.recordingsDeleted(byChoosing: tmpDir.appendingPathComponent("other")))
            }
        }
    }

    func testCompactionDoesNotRunInSuchASessionAndSaysSo() async throws {
        try Data("{damaged".utf8).write(to: snapshot)
        let pc = makeController()
        pc.rebuild(recoversStagedRecordings: false)

        await pc.compressExistingRecordings()

        XCTAssertEqual(pc.recordingCompaction.lastRequestedRun?.notRun, .queueStateUnreadable)
    }

    // MARK: - Helpers

    private func registerDueRecording(in registry: RecordingRetentionRegistry) throws -> URL {
        let root = settings.effectiveOutputDir
        let recording = root.appendingPathComponent("recordings/standup\(RecordingFileSuffix.mix)")
        let notes = root.appendingPathComponent("standup.md")
        try FileManager.default.createDirectory(at: recording.deletingLastPathComponent(), withIntermediateDirectories: true)
        for file in [recording, notes] {
            try Data("content".utf8).write(to: file)
        }
        let id = UUID()
        registry.register(jobID: id, paths: [recording], root: root, recordedAt: Date(timeIntervalSinceNow: -3600))
        registry.markEligible(jobID: id, output: notes, at: Date())
        return recording
    }

    private func stageMix() throws -> URL {
        let staging = tmpDir.appendingPathComponent("staging", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        let mix = staging.appendingPathComponent("20261030_120000\(RecordingFileSuffix.mix)")
        try FileManager.default.moveItem(at: createTestAudioFile(in: tmpDir), to: mix)
        return mix
    }

    /// As a job leaves it whose recording could not be moved.
    private func leaveBehind(_ mix: URL, stem: String = "20261030_1200_recovered_ab12cd34") {
        StagingLeftoverList(logDir: tmpDir).replaceEntries(
            naming: [], with: StagingLeftover(stem: stem, mix: mix, app: nil, mic: nil),
        )
    }

    private func assertNothingMoves(_ mix: URL) async {
        let pc = makeController()
        pc.restoreSavedJobsAtLaunch()
        await pc.queue.lastLeftoverMove?.value
        XCTAssertNil(pc.queue.engine, "test premise")
        XCTAssertTrue(FileManager.default.fileExists(atPath: mix.path), "moved at launch")

        for step in ["by the first queue", "by the next queue"] {
            pc.rebuild(recoversStagedRecordings: false)
            await pc.queue.lastLeftoverMove?.value
            XCTAssertTrue(FileManager.default.fileExists(atPath: mix.path), "moved \(step)")
        }
    }

    private func waitingJob(_ mix: URL) -> PipelineJob {
        PipelineJob(meetingTitle: "Budget", appName: "Zoom", mixPath: mix, appPath: nil, micPath: nil, micDelay: 0)
    }

    private func makeIdleQueue() -> PipelineQueue {
        PipelineQueue(
            engine: MockEngine(), diarizationFactory: { MockDiarization() }, protocolGeneratorFactory: { nil },
            outputDir: tmpDir.appendingPathComponent("output"), logDir: tmpDir,
            stagingDir: tmpDir.appendingPathComponent("staging"), inFlightRuns: InFlightRunRegistry(),
        )
    }

    private var snapshot: URL {
        tmpDir.appendingPathComponent(PipelineSnapshot.snapshotFilename)
    }

    private func save(_ jobs: [PipelineJob], unreadable path: String?) throws {
        var entries = try XCTUnwrap(try JSONSerialization.jsonObject(with: JSONEncoder().encode(jobs)) as? [Any])
        if let path {
            entries.append(["meetingTitle": "Budget", "state": "summarizing", "mixPath": URL(fileURLWithPath: path).absoluteString])
        }
        try JSONSerialization.data(withJSONObject: entries).write(to: snapshot)
    }

    private func failedJob(_ title: String, mix: URL? = nil) -> PipelineJob {
        var job = PipelineJob(meetingTitle: title, appName: "Zoom", mixPath: mix, appPath: nil, micPath: nil, micDelay: 0)
        job.state = .error
        return job
    }

    private func copies() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: tmpDir.path).filter { $0.hasPrefix("pipeline_queue.json.corrupt-") }
    }

    private func makeController() -> PipelineController {
        let pc = PipelineController(
            settings: settings, notifier: notifier,
            queueEnvironment: IsolatedQueueEnvironment.make(logDir: tmpDir, initialQueue: nil),
        )
        pc.activate { MockEngine() }
        return pc
    }
}
