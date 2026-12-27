@testable import Audio
@testable import Core
@testable import MeetingTranscriber
import os
@testable import Pipeline
@testable import SpeechProcessing
import XCTest

/// Recordings a move to the output folder left in staging: marked processed,
/// so orphan recovery passes them by, and with no job that would offer them.
/// The app lists what it leaves there, and only that is moved later.
@MainActor
final class StagingLeftoversTests: XCTestCase {
    // swiftlint:disable implicitly_unwrapped_optional
    private var tmpDir: URL!
    private var settings: AppSettings!
    // swiftlint:enable implicitly_unwrapped_optional
    private let notifier = RecordingNotifier()
    private let stem = "20261030_120000"
    /// What the job called its transcript.
    private let jobStem = "20261030_1200_standup_ab12cd34"

    override func setUp() async throws {
        try await super.setUp()
        tmpDir = try makeTempDirectory(prefix: "staging_leftovers")
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        let suite = "StagingLeftoversTests-\(getpid())-\(UUID().uuidString)"
        settings = try AppSettings(
            defaults: XCTUnwrap(DefaultsSuite.open(suite)), defaultOutputDir: tmpDir.appendingPathComponent("output", isDirectory: true),
        )
        addTeardownBlock { DefaultsSuite.remove(suite) }
    }

    override func tearDown() async throws {
        if let tmpDir { try? FileManager.default.removeItem(at: tmpDir) }
        try await super.tearDown()
    }

    // MARK: - When

    /// The likeliest way there: the job failed because the output folder could
    /// not be written, and so did the move when it was dismissed.
    func testARecordingDismissedWhileTheFolderCouldNotBeWrittenIsMovedByTheNextQueue() async throws {
        let pc = makeController()
        pc.rebuild()
        let output = settings.effectiveOutputDir
        let job = try await dismissWhileBlocked(in: pc.queue)
        XCTAssertEqual(notifier.calls.map(\.title), [], "nothing has moved yet")

        try FileManager.default.removeItem(at: output)
        pc.rebuild()
        await pc.queue.lastLeftoverMove?.value

        XCTAssertEqual(names(in: stagingDir), [])
        XCTAssertEqual(
            names(in: recordings(in: output)), RecordingFileSuffix.all.map { job.artifactStem + $0 }.sorted(), "the job's own name",
        )
        XCTAssertEqual(pc.queue.jobs.map(\.id), [], "moved, never processed")
        XCTAssertEqual(list.load(), [])
        XCTAssertEqual(notifier.calls.map(\.title), ["Recordings Moved"])
        XCTAssertEqual(notifier.calls.first?.body.contains(recordings(in: output).path), true, "says where")

        pc.rebuild()
        await pc.queue.lastLeftoverMove?.value
        XCTAssertEqual(notifier.calls.count, 1, "told once")
    }

    /// No saved job and no user action: no queue is built.
    func testALaunchMovesARecordingThatWasLeftBehind() async throws {
        try leaveBehind([RecordingFileSuffix.mix])
        _ = try RecordingSidecar.writeTestRecordingSidecar(besideMix: staged(RecordingFileSuffix.mix))
        let pc = makeController()

        pc.restoreSavedJobsAtLaunch()
        await pc.queue.lastLeftoverMove?.value

        XCTAssertNil(pc.queue.engine, "test premise")
        XCTAssertEqual(names(in: stagingDir), [])
        XCTAssertEqual(
            names(in: recordings(in: settings.effectiveOutputDir)),
            [jobStem + RecordingFileSuffix.mix, jobStem + RecordingSidecar.recordingFilenameSuffix].sorted(),
        )
        XCTAssertEqual(notifier.calls.map(\.title), ["Recordings Moved"])
    }

    /// The notes and the transcript are there under the job's name, and the
    /// job itself is dropped at the next launch.
    func testAFinishedJobWhoseMoveFailedIsMadeUpForAfterAQuit() async throws {
        let job = try await finishWhileBlocked(makeQueue(engine: speakingEngine()))
        let output = settings.effectiveOutputDir
        let next = makeQueue()
        next.loadSnapshot()
        await moveLeftovers(of: next)

        XCTAssertEqual(names(in: stagingDir), [])
        XCTAssertTrue(names(in: recordings(in: output)).contains(job.artifactStem + RecordingFileSuffix.mix))
    }

    /// Cut short by a quit: the list is written before the move, not after.
    func testARecordingIsListedBeforeItsMoveStarts() async throws {
        let queue = makeQueue()
        try stage(tracks: [RecordingFileSuffix.mix])
        let id = queue.insertJobForTesting(mixPath: staged(RecordingFileSuffix.mix), state: .error)

        queue.removeJob(id: id)
        XCTAssertEqual(list.load().map(\.mix), [staged(RecordingFileSuffix.mix)])
        await queue.lastRecordingRelocation?.value

        XCTAssertEqual(list.load(), [])
    }

    func testItWaitsForTheChosenFolderAndIsMovedWhenItsDriveIsMounted() async throws {
        let chosen = tmpDir.appendingPathComponent("chosen", isDirectory: true)
        try FileManager.default.createDirectory(at: chosen, withIntermediateDirectories: true)
        settings.setCustomOutputDir(chosen)
        let bookmark = settings.customOutputDirBookmark
        settings.customOutputDirBookmark = Data([0xDE, 0xAD, 0xBE, 0xEF]) // never resolves
        try leaveBehind([RecordingFileSuffix.mix])
        let pc = makeController()

        pc.restoreSavedJobsAtLaunch()
        await pc.queue.lastLeftoverMove?.value
        XCTAssertEqual(names(in: stagingDir).count, 1, "moved to the default folder")

        settings.customOutputDirBookmark = bookmark
        pc.restoreSavedJobsAtLaunch() // what a mount asks for first
        await pc.queue.lastLeftoverMove?.value

        XCTAssertEqual(names(in: stagingDir), [])
        XCTAssertEqual(names(in: recordings(in: chosen)).count, 1)
    }

    /// A chosen folder that is missing is a drive that is away: neither made
    /// new under its mount point nor counted as a failure.
    func testAFolderThatIsMissingIsNotCreatedAndIsTriedAgain() async throws {
        try leaveBehind([RecordingFileSuffix.mix])
        let queue = makeQueue()
        let drive = tmpDir.appendingPathComponent("drive", isDirectory: true)

        await moveLeftovers(of: queue, to: drive, mustExist: true)
        XCTAssertFalse(exists(drive))
        XCTAssertEqual(names(in: stagingDir).count, 1)

        try FileManager.default.createDirectory(at: drive, withIntermediateDirectories: true)
        await moveLeftovers(of: queue, to: drive, mustExist: true)
        XCTAssertEqual(names(in: stagingDir), [])
    }

    func testTheMessageCountsTheRecordingsAndNamesTheFolder() {
        let root = URL(fileURLWithPath: "/share/Meetings")
        XCTAssertEqual(
            PipelineQueue.leftoversMovedMessage(count: 1, root: root),
            "A recording that could not be moved earlier is now in /share/Meetings/recordings.",
        )
        XCTAssertEqual(
            PipelineQueue.leftoversMovedMessage(count: 3, root: root),
            "3 recordings that could not be moved earlier are now in /share/Meetings/recordings.",
        )
    }

    // MARK: - What stays

    /// From before the list existed: can be years of them, dismissed ones too.
    func testRecordingsEarlierVersionsLeftStay() async throws {
        try stage(tracks: RecordingFileSuffix.all)
        ProcessedRecordingsLedger(logDir: tmpDir).markProcessed(mixPath: staged(RecordingFileSuffix.mix))
        let pc = makeController()

        pc.restoreSavedJobsAtLaunch()
        await pc.queue.lastLeftoverMove?.value
        pc.rebuild()
        await pc.queue.lastLeftoverMove?.value

        XCTAssertEqual(names(in: stagingDir).count, 3)
        XCTAssertFalse(exists(recordings(in: settings.effectiveOutputDir)))
        XCTAssertEqual(notifier.calls.map(\.title), [])
    }

    /// At launch the failed job is only in the snapshot.
    func testARecordingAFailedJobKeepsForRetryStays() async throws {
        try leaveBehind([RecordingFileSuffix.mix])
        var failed = job(staged(RecordingFileSuffix.mix))
        failed.state = .error
        var running = job(nil)
        running.state = .waiting // keeps the launch from building the queue
        try JSONEncoder().encode([failed, running]).write(to: tmpDir.appendingPathComponent(PipelineSnapshot.snapshotFilename))
        let pc = makeController()

        pc.restoreSavedJobsAtLaunch()
        await pc.queue.lastLeftoverMove?.value

        XCTAssertNil(pc.queue.engine, "test premise")
        XCTAssertEqual(names(in: stagingDir).count, 1)
    }

    func testAnUnreadableJobListLeavesEverythingWhereItIs() async throws {
        try leaveBehind([RecordingFileSuffix.mix])
        try Data("{".utf8).write(to: tmpDir.appendingPathComponent(PipelineSnapshot.snapshotFilename))
        let queue = makeQueue(withEngine: false)

        await moveLeftovers(of: queue)

        XCTAssertEqual(names(in: stagingDir).count, 1)
    }

    func testARecordingThatIsBeingMovedOrProcessedStays() async throws {
        try leaveBehind([RecordingFileSuffix.mix])
        let mix = staged(RecordingFileSuffix.mix)
        let runs = InFlightRunRegistry()
        let queue = makeQueue(inFlightRuns: runs)

        let claim = runs.beginMoving([mix])
        await moveLeftovers(of: queue)
        XCTAssertEqual(names(in: stagingDir).count, 1, "being moved")

        runs.endMoving(claim)
        let run = UUID()
        XCTAssertEqual(runs.begin(jobID: run, mixPath: mix), .claimed)
        await moveLeftovers(of: queue)
        XCTAssertEqual(names(in: stagingDir).count, 1, "being processed")

        runs.end(jobID: run)
        await moveLeftovers(of: queue)
        XCTAssertEqual(names(in: stagingDir), [])
        XCTAssertEqual(runs.movingRecordings, [])
    }

    /// The launch asks an idle queue, and a rebuild right after it another one.
    func testAQueueThatReplacesAnotherStartsNoSecondMoveOfTheSameFiles() async throws {
        try leaveBehind([RecordingFileSuffix.mix])
        let runs = InFlightRunRegistry()
        let (first, second) = (makeQueue(inFlightRuns: runs), makeQueue(inFlightRuns: runs))
        let destination = LeftoverDestination(root: settings.effectiveOutputDir, mustExist: false)
        first.moveRecordingsLeftInStaging(to: { destination }, report: { _ in })
        first.retire()

        second.moveRecordingsLeftInStaging(to: { destination }, report: { _ in })
        XCTAssertNil(second.lastLeftoverMove)
        await first.lastLeftoverMove?.value

        XCTAssertEqual(names(in: stagingDir), [])
    }

    func testTheMoveOfADismissedRecordingClaimsItsFiles() async throws {
        try stage(tracks: [RecordingFileSuffix.mix])
        let mix = staged(RecordingFileSuffix.mix)
        let runs = InFlightRunRegistry()
        let queue = makeQueue(inFlightRuns: runs)
        let id = queue.insertJobForTesting(mixPath: mix, state: .error)

        queue.removeJob(id: id)
        XCTAssertEqual(runs.movingRecordings, [mix.standardizedFileURL.path])
        await queue.lastRecordingRelocation?.value

        XCTAssertEqual(runs.movingRecordings, [])
    }

    // MARK: - A move that fails half-way

    /// The rest arrives under the name the first part already has.
    func testTheMixStaysUntilItsTracksAreMovedAndAllGetOneName() async throws {
        try stage(tracks: RecordingFileSuffix.all)
        let refusing = makeQueue(move: refusingAppTrack)
        let job = failedDualSourceJob()
        refusing.insertJobForTesting(job)

        refusing.removeJob(id: job.id)
        await refusing.lastRecordingRelocation?.value
        XCTAssertEqual(names(in: stagingDir), [stem + RecordingFileSuffix.app, stem + RecordingFileSuffix.mix])

        await moveLeftovers(of: makeQueue())
        XCTAssertEqual(names(in: stagingDir), [])
        XCTAssertEqual(
            names(in: recordings(in: settings.effectiveOutputDir)), RecordingFileSuffix.all.map { job.artifactStem + $0 }.sorted(),
        )
    }

    /// A full drive would be filled again with every mounted disk image.
    func testAFailedMoveIsNotRepeatedInThisSessionUntilTheFolderChanges() async throws {
        try leaveBehind([RecordingFileSuffix.mix])
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        let queue = makeQueue { _, _ in
            attempts.withLock { $0 += 1 }
            throw CocoaError(.fileWriteOutOfSpace)
        }

        await moveLeftovers(of: queue)
        await moveLeftovers(of: queue)
        XCTAssertEqual(attempts.withLock { $0 }, 1)
        XCTAssertEqual(names(in: stagingDir).count, 1)

        await moveLeftovers(of: queue, to: tmpDir.appendingPathComponent("other", isDirectory: true))
        XCTAssertEqual(attempts.withLock { $0 }, 2)
    }

    /// A copy that was complete when the app quit, with its source still
    /// there, or one cut short: the same name is written again, once.
    func testAFileOfAnInterruptedMoveIsReplaced() async throws {
        try leaveBehind([RecordingFileSuffix.mix])
        let folder = recordings(in: settings.effectiveOutputDir)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: folder.appendingPathComponent(jobStem + RecordingFileSuffix.mix))
        try Data("half".utf8).write(to: folder.appendingPathComponent(".\(jobStem)\(RecordingFileSuffix.mix).partial"))
        let acrossVolumes = makeQueue { try PipelineQueue.moveIntoPlace($0, to: $1, asIfAcrossVolumes: true) }

        await moveLeftovers(of: acrossVolumes)

        XCTAssertEqual(names(in: folder), [jobStem + RecordingFileSuffix.mix])
        XCTAssertEqual(
            try Data(contentsOf: folder.appendingPathComponent(jobStem + RecordingFileSuffix.mix)), Data(RecordingFileSuffix.mix.utf8),
        )
        XCTAssertEqual(names(in: stagingDir), [])
    }

    // MARK: - Retention

    /// It is the only copy of the meeting.
    func testADismissedRecordingWithoutAnOutputIsNeverDue() async throws {
        let pc = makeController()
        pc.rebuild()
        try stage(tracks: [RecordingFileSuffix.mix])
        let id = pc.queue.insertJobForTesting(mixPath: staged(RecordingFileSuffix.mix), state: .error)

        pc.queue.removeJob(id: id)
        await pc.queue.lastRecordingRelocation?.value

        XCTAssertEqual(names(in: stagingDir), [], "test premise")
        XCTAssertEqual(pc.recordingRetention.registry.entries, [])
    }

    func testALeftoverWithoutAnOutputIsNeverDue() async throws {
        try leaveBehind([RecordingFileSuffix.mix])
        let pc = makeController()

        pc.restoreSavedJobsAtLaunch()
        await pc.queue.lastLeftoverMove?.value

        XCTAssertEqual(names(in: stagingDir), [], "test premise")
        XCTAssertEqual(pc.recordingRetention.registry.entries, [])
    }

    /// Counted from the move: until then nobody could find the recording.
    func testAFinishedRecordingMovedAfterAQuitFallsUnderTheRetentionPeriodFromTheDayOfTheMove() async throws {
        let job = try await finishWhileBlocked(makeQueue(engine: speakingEngine()))
        let pc = makeController()
        let before = Date()

        pc.restoreSavedJobsAtLaunch()
        pc.rebuild() // drops the finished job, which holds its recording until then
        await pc.queue.lastLeftoverMove?.value

        try assertRetained(pc.recordingRetention.registry, since: before, of: job)
    }

    func testAFinishedRecordingMovedByTheCleanupFallsUnderTheRetentionPeriodFromTheDayOfTheMove() async throws {
        let registry = RecordingRetentionRegistry(path: tmpDir.appendingPathComponent(RecordingRetentionRegistry.filename))
        let queue = makeQueue(engine: speakingEngine(), registry: registry)
        let job = try await finishWhileBlocked(queue)
        XCTAssertEqual(registry.entries, [], "test premise")
        let before = Date()

        queue.removeJob(id: job.id)
        await queue.lastRecordingRelocation?.value

        try assertRetained(registry, since: before, of: job)
    }

    /// The name is the target of a move that replaces what is there.
    func testAnEntryWhoseNameLeadsOutOfTheFolderIsIgnored() async throws {
        for stem in ["../notes", "a/b", "..", ""] {
            try leaveBehind([RecordingFileSuffix.mix], as: stem)

            await moveLeftovers(of: makeQueue())

            XCTAssertEqual(names(in: stagingDir).count, 1, stem)
        }
    }

    // MARK: - Fixture

    private var stagingDir: URL {
        tmpDir.appendingPathComponent("staging", isDirectory: true)
    }

    private var list: StagingLeftoverList {
        StagingLeftoverList(logDir: tmpDir)
    }

    private let refusingAppTrack: PipelineQueue.MoveRecordingFile = { source, destination in
        if source.lastPathComponent.hasSuffix(RecordingFileSuffix.app) { throw CocoaError(.fileWriteOutOfSpace) }
        try PipelineQueue.liveMoveRecordingFile(source, destination)
    }

    private func recordings(in output: URL) -> URL {
        output.appendingPathComponent("recordings")
    }

    private func staged(_ suffix: String) -> URL {
        stagingDir.appendingPathComponent(stem + suffix)
    }

    private func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    private func names(in folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
    }

    private func stage(tracks: [String]) throws {
        for suffix in tracks {
            try Data(suffix.utf8).write(to: staged(suffix))
        }
    }

    /// As a failed move of an earlier session leaves it.
    private func leaveBehind(_ tracks: [String], as stem: String? = nil) throws {
        try stage(tracks: tracks)
        func ifStaged(_ suffix: String) -> URL? {
            tracks.contains(suffix) ? staged(suffix) : nil
        }
        list.replaceEntries(naming: tracks.map(staged), with: StagingLeftover(
            stem: stem ?? jobStem, mix: ifStaged(RecordingFileSuffix.mix), app: ifStaged(RecordingFileSuffix.app),
            mic: ifStaged(RecordingFileSuffix.mic),
        ))
    }

    /// Dismisses a failed job while a file sits where the output folder belongs.
    private func dismissWhileBlocked(in queue: PipelineQueue) async throws -> PipelineJob {
        try stage(tracks: RecordingFileSuffix.all)
        try Data().write(to: settings.effectiveOutputDir)
        let job = failedDualSourceJob()
        queue.insertJobForTesting(job)
        queue.removeJob(id: job.id)
        await queue.lastRecordingRelocation?.value
        XCTAssertEqual(names(in: stagingDir).count, 3, "test premise")
        return job
    }

    private func speakingEngine() -> MockEngine {
        let engine = MockEngine()
        engine.segmentsToReturn = [TimestampedSegment(start: 0, end: 5, text: "Hello")]
        return engine
    }

    /// Runs a job to its end while a file sits where its recording belongs,
    /// and takes that file away again.
    private func finishWhileBlocked(_ queue: PipelineQueue) async throws -> PipelineJob {
        try FileManager.default.moveItem(at: createTestAudioFile(in: tmpDir), to: staged(RecordingFileSuffix.mix))
        let output = settings.effectiveOutputDir
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        try Data().write(to: recordings(in: output))
        let job = job(staged(RecordingFileSuffix.mix))
        queue.enqueue(job)
        await queue.awaitProcessing()
        XCTAssertEqual(queue.jobs.first?.state, .done, "test premise")
        await queue.awaitSnapshotFlush()
        try FileManager.default.removeItem(at: recordings(in: output))
        return job
    }

    /// Due by the day of the move, and only while the output is there.
    private func assertRetained(_ registry: RecordingRetentionRegistry, since before: Date, of job: PipelineJob) throws {
        let entry = try XCTUnwrap(registry.entries.first)
        XCTAssertEqual(registry.entries.count, 1)
        XCTAssertGreaterThanOrEqual(entry.recordedAt, before)
        XCTAssertEqual(entry.paths.map(\.lastPathComponent), [job.artifactStem + RecordingFileSuffix.mix])
        let day: TimeInterval = 86400
        let settings = RecordingRetentionSettings(enabled: true, days: 30)
        func decision(after days: Double) -> RecordingRetentionDecision {
            RecordingRetentionPolicy.decide(
                entry, now: entry.recordedAt.addingTimeInterval(days * day), settings: settings,
                environment: .live(excludedPaths: [], scopedRoot: nil),
            )
        }
        XCTAssertEqual(decision(after: 29), .keep(.withinRetention))
        XCTAssertEqual(decision(after: 31), .delete(entry.paths))
        try FileManager.default.removeItem(at: XCTUnwrap(entry.outputPath))
        XCTAssertEqual(decision(after: 31), .keep(.outputMissing))
    }

    private func failedDualSourceJob() -> PipelineJob {
        var job = PipelineJob(
            meetingTitle: "Standup", appName: "Teams", mixPath: staged(RecordingFileSuffix.mix),
            appPath: staged(RecordingFileSuffix.app), micPath: staged(RecordingFileSuffix.mic), micDelay: 0,
        )
        job.state = .error
        return job
    }

    private func job(_ mix: URL?) -> PipelineJob {
        PipelineJob(meetingTitle: "Standup", appName: "Teams", mixPath: mix, appPath: nil, micPath: nil, micDelay: 0)
    }

    private func moveLeftovers(of queue: PipelineQueue, to folder: URL? = nil, mustExist: Bool = false) async {
        let destination = LeftoverDestination(root: folder ?? settings.effectiveOutputDir, mustExist: mustExist)
        queue.moveRecordingsLeftInStaging(to: { destination }, report: { _ in })
        await queue.lastLeftoverMove?.value
    }

    private func makeQueue(
        withEngine: Bool = true, engine: MockEngine = MockEngine(), inFlightRuns: InFlightRunRegistry? = nil,
        registry: RecordingRetentionRegistry? = nil,
        move: @escaping PipelineQueue.MoveRecordingFile = PipelineQueue.liveMoveRecordingFile,
    ) -> PipelineQueue {
        guard withEngine else { return PipelineQueue(logDir: tmpDir, stagingDir: stagingDir) }
        return PipelineQueue(
            engine: engine, diarizationFactory: { MockDiarization() }, protocolGeneratorFactory: { nil },
            outputDir: settings.effectiveOutputDir, logDir: tmpDir, stagingDir: stagingDir,
            inFlightRuns: inFlightRuns ?? InFlightRunRegistry(),
            recordingRetention: registry.map { RecordingRetention(registry: $0) { .init(enabled: false, days: 0) } },
            moveRecordingFile: move,
        )
    }

    private func makeController() -> PipelineController {
        let pc = PipelineController(
            settings: settings, notifier: notifier, queueEnvironment: IsolatedQueueEnvironment.make(logDir: tmpDir),
        )
        let engine = MockEngine()
        pc.activate { engine }
        return pc
    }
}
