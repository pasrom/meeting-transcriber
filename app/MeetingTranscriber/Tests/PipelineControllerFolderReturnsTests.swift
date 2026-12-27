@testable import Audio
@testable import Core
@testable import MeetingTranscriber
import os
@testable import Pipeline
@testable import SpeechProcessing
import XCTest

/// The chosen output folder is away when the queue is built, and comes back:
/// what is recorded or imported from then on has to land there, without
/// swapping folders under a job that runs. A deleted folder that is created
/// again stands in for a drive that is connected again; its bookmark stops
/// resolving and resolves again the same way.
@MainActor
final class PipelineControllerFolderReturnsTests: XCTestCase {
    // swiftlint:disable implicitly_unwrapped_optional
    private var tmpDir: URL!
    private var settings: AppSettings!
    private var chosen: URL!
    // swiftlint:enable implicitly_unwrapped_optional
    private let engine = MockEngine()
    private let notifier = RecordingNotifier()
    private var recoveries = 0
    /// What the attempt to mount the volume does. Runs off the main actor.
    private var mount: @Sendable () -> Void = {}

    override func setUp() async throws {
        try await super.setUp()
        tmpDir = try makeTempDirectory(prefix: "PipelineControllerFolderReturns")
        let suite = "PipelineControllerFolderReturnsTests-\(getpid())-\(UUID().uuidString)"
        settings = try AppSettings(
            defaults: XCTUnwrap(DefaultsSuite.open(suite)),
            defaultOutputDir: tmpDir.appendingPathComponent("default-output", isDirectory: true),
        )
        settings.protocolProvider = .none
        settings.diarize = false
        addTeardownBlock { DefaultsSuite.remove(suite) }
        engine.segmentsToReturn = [.init(start: 0, end: 1, text: "spoken")]
        chosen = tmpDir.appendingPathComponent("chosen", isDirectory: true)
        try connectFolder()
        settings.setCustomOutputDir(chosen)
    }

    override func tearDown() async throws {
        settings = nil
        try await super.tearDown()
    }

    private func connectFolder() throws {
        try FileManager.default.createDirectory(at: chosen, withIntermediateDirectories: true)
    }

    private func disconnectFolder() throws {
        try FileManager.default.removeItem(at: chosen)
    }

    private func makeController() -> PipelineController {
        var environment = IsolatedQueueEnvironment.make(logDir: tmpDir.appendingPathComponent("log", isDirectory: true))
        environment.recoverStagedRecordings = { [weak self] _ in self?.recoveries += 1 }
        environment.mountOutputVolume = { [mount] _ in mount() }
        let pc = PipelineController(settings: settings, notifier: notifier, queueEnvironment: environment)
        pc.activate { [engine] in engine }
        return pc
    }

    private func path(_ url: URL?) -> String? {
        url?.resolvingSymlinksInPath().standardizedFileURL.path
    }

    private func importFile(into pc: PipelineController) async throws -> JobStatusDTO {
        let result = try await pc.transcribeAndWait(
            path: createTestAudioFile(in: tmpDir), maxWaitSeconds: 60, pollInterval: .milliseconds(10),
        )
        guard case let .completed(job) = result else {
            XCTFail("the import did not finish: \(result)")
            throw CancellationError()
        }
        XCTAssertEqual(job.state, .done, job.error ?? "")
        return job
    }

    private func transcripts(in root: URL) -> [String] {
        let folder = root.appendingPathComponent("protocols")
        return ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasSuffix(".txt") }
    }

    private func mountingConnectsTheFolder() {
        mount = { [chosen] in
            guard let chosen else { return }
            try? FileManager.default.createDirectory(at: chosen, withIntermediateDirectories: true)
        }
    }

    // MARK: - The volume can be mounted

    /// The very first import: the queue is built and the job is in it before
    /// the volume is there, and still nothing goes to the fallback folder.
    func testAnImportWaitsForTheVolumeToBeMounted() async throws {
        try disconnectFolder()
        mountingConnectsTheFolder()
        let pc = makeController()

        _ = try await importFile(into: pc)

        XCTAssertEqual(transcripts(in: chosen).count, 1)
        XCTAssertEqual(transcripts(in: settings.defaultOutputDir), [])
        XCTAssertEqual(engine.transcribeCallCount, 1)
        XCTAssertFalse(notifier.calls.map(\.title).contains(OutputDirectoryResolver.unavailableTitle))
    }

    /// A watch start builds the queue long before there is a job.
    func testAnIdleQueueMovesOnceTheVolumeIsMounted() async throws {
        try disconnectFolder()
        mountingConnectsTheFolder()
        let pc = makeController()

        pc.rebuild()
        await waitFor(path(pc.queue.outputDir) == path(chosen), timeout: .seconds(5))

        XCTAssertEqual(path(pc.queue.outputDir), path(chosen))
        XCTAssertEqual(notifier.calls.map(\.title), [])
    }

    func testAFolderThatStaysAwayIsReportedOnceAndTheJobRuns() async throws {
        try disconnectFolder()
        let pc = makeController()

        _ = try await importFile(into: pc)
        _ = try await importFile(into: pc)

        XCTAssertEqual(transcripts(in: settings.defaultOutputDir).count, 2)
        XCTAssertEqual(notifier.calls.count { $0.title == OutputDirectoryResolver.unavailableTitle }, 1)
    }

    /// The user hears of it at the watch start, not after the first meeting.
    func testAQueueBuiltOnTheDefaultFolderSaysSoBeforeThereIsAJob() async throws {
        try disconnectFolder()
        let pc = makeController()

        pc.rebuild()
        await waitFor(!notifier.calls.isEmpty, timeout: .seconds(5))

        XCTAssertEqual(notifier.calls.map(\.title), [OutputDirectoryResolver.unavailableTitle])
    }

    /// Nothing else mounts it at launch.
    func testTheLaunchRestoreHasTheVolumeMounted() async throws {
        var job = PipelineJob(
            meetingTitle: "Standup", appName: "Teams", mixPath: nil, appPath: nil, micPath: nil, micDelay: 0,
        )
        job.state = .error
        let logDir = tmpDir.appendingPathComponent("log", isDirectory: true)
        try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        try PipelineSnapshot.save([job], to: logDir)
        try disconnectFolder()
        mountingConnectsTheFolder()
        let restoring = makeController()

        restoring.restoreSavedJobsAtLaunch()
        await waitFor(!restoring.queue.jobs.isEmpty, timeout: .seconds(5))

        XCTAssertEqual(restoring.queue.jobs.map(\.id), [job.id])
        XCTAssertEqual(path(restoring.queue.outputDir), path(chosen))
    }

    // MARK: - The folder is back

    func testAMountedVolumeBringsTheIdleQueueBackToTheChosenFolder() async throws {
        try disconnectFolder()
        let pc = makeController()
        pc.ensureQueue()
        XCTAssertEqual(path(pc.queue.outputDir), path(settings.defaultOutputDir), "test premise: the fallback folder")
        // The look a queue built on it starts must be over, or it finds the folder.
        await waitFor(!notifier.calls.isEmpty, timeout: .seconds(5))
        XCTAssertEqual(notifier.calls.count, 1, "test premise")

        try connectFolder()
        await pc.volumeWasMounted()

        XCTAssertEqual(path(pc.queue.outputDir), path(chosen))
    }

    /// Any volume that is mounted would ask for the login of a share that is
    /// away.
    func testAMountedVolumeDoesNotMountTheOneWithTheOutputFolder() async throws {
        try disconnectFolder()
        let serverIsUp = tmpDir.appendingPathComponent("server-is-up")
        mount = { [chosen] in
            guard let chosen, FileManager.default.fileExists(atPath: serverIsUp.path) else { return }
            try? FileManager.default.createDirectory(at: chosen, withIntermediateDirectories: true)
        }
        let pc = makeController()
        pc.ensureQueue()
        await waitFor(!notifier.calls.isEmpty, timeout: .seconds(5))
        XCTAssertEqual(notifier.calls.count, 1, "test premise: the look of the new queue is over")
        try Data().write(to: serverIsUp)

        await pc.volumeWasMounted()

        XCTAssertFalse(FileManager.default.fileExists(atPath: chosen.path))
    }

    /// Nothing else reads the file again before Settings is opened the next time.
    func testAMountedVolumeUpdatesWhatSettingsSaysAboutTheVocabularyFile() async throws {
        let share = tmpDir.appendingPathComponent("share", isDirectory: true)
        let away = tmpDir.appendingPathComponent("away", isDirectory: true)
        try FileManager.default.createDirectory(at: share, withIntermediateDirectories: true)
        try Data("Kubernetes".utf8).write(to: share.appendingPathComponent("terms.txt"))
        settings.setCustomVocabularyPath(share.appendingPathComponent("terms.txt").path)
        try FileManager.default.moveItem(at: share, to: away)
        settings.refreshCustomVocabularyValidation()
        XCTAssertEqual(settings.customVocabularyValidation, .unavailable, "test premise")

        try FileManager.default.moveItem(at: away, to: share)
        await makeController().volumeWasMounted()

        XCTAssertEqual(settings.customVocabularyValidation, .ready(termCount: 1))
    }

    func testAMountedVolumeWithoutTheFolderLeavesTheQueueAlone() async throws {
        try disconnectFolder()
        let pc = makeController()
        pc.ensureQueue()
        let built = pc.queue

        await pc.volumeWasMounted()

        XCTAssertIdentical(pc.queue, built)
    }

    /// Nothing announces every way a folder comes back, so a job looks for it
    /// before it starts.
    func testTheNextImportGoesToTheChosenFolderOnceItIsBack() async throws {
        try disconnectFolder()
        let pc = makeController()
        _ = try await importFile(into: pc)
        XCTAssertEqual(transcripts(in: settings.defaultOutputDir).count, 1, "test premise: the fallback folder")

        try connectFolder()
        let job = try await importFile(into: pc)

        XCTAssertEqual(transcripts(in: chosen).count, 1, job.transcriptPath ?? "")
        XCTAssertEqual(transcripts(in: settings.defaultOutputDir).count, 1)
        XCTAssertEqual(engine.transcribeCallCount, 2, "a job handed to the new queue ran twice")
    }

    /// A job queued behind another one has not chosen a folder yet.
    func testAJobQueuedBehindARunningOneGoesToTheFolderThatCameBackMeanwhile() async throws {
        try disconnectFolder()
        let pc = makeController()
        pc.ensureQueue()
        let first = try PipelineJob(
            meetingTitle: "first", appName: "File", mixPath: createTestAudioFile(in: tmpDir),
            appPath: nil, micPath: nil, micDelay: 0,
        )
        let second = try PipelineJob(
            meetingTitle: "second", appName: "File", mixPath: createTestAudioFile(in: tmpDir),
            appPath: nil, micPath: nil, micDelay: 0,
        )
        let built = pc.queue
        built.onJobStateChange = { [weak self] job, _, state in
            guard job.id == first.id, state == .transcribing else { return }
            try? self?.connectFolder()
            guard let resolution = self?.settings.outputDirectoryResolution else { return }
            pc.rebuildIfOutputFolderChanged(found: resolution)
            XCTAssertIdentical(pc.queue, built, "the queue was replaced under a running job")
        }
        built.enqueue(first)
        built.enqueue(second)

        _ = await pc.waitForTerminal(jobID: second.id, maxWaitSeconds: 60, pollInterval: .milliseconds(10))

        XCTAssertEqual(transcripts(in: settings.defaultOutputDir).filter { $0.contains("first") }.count, 1)
        XCTAssertEqual(transcripts(in: chosen).filter { $0.contains("second") }.count, 1)
        XCTAssertEqual(engine.transcribeCallCount, 2)
    }

    /// Its naming data is on this queue only.
    func testAMeetingWaitingForNamesKeepsTheQueue() async throws {
        try disconnectFolder()
        let pc = makeController()
        pc.ensureQueue()
        let built = pc.queue
        built.insertJobForTesting(mixPath: tmpDir.appendingPathComponent("waiting.wav"), state: .speakerNamingPending)

        try connectFolder()
        await pc.volumeWasMounted()
        _ = try await importFile(into: pc)

        XCTAssertIdentical(pc.queue, built)
    }

    /// Its naming data is on the folder that was away, so this queue has none.
    func testAMeetingWhoseNamingDataWasAwayMovesToTheNewQueueAndCanBeNamed() async throws {
        var job = PipelineJob(meetingTitle: "Standup", appName: "Teams", mixPath: nil, appPath: nil, micPath: nil, micDelay: 0)
        job.state = .speakerNamingPending
        job.namingSlug = "standup"
        job.recordSidecarOutputDir(chosen)
        let log = tmpDir.appendingPathComponent("log", isDirectory: true)
        try FileManager.default.createDirectory(at: log, withIntermediateDirectories: true)
        try JSONEncoder().encode([job]).write(to: log.appendingPathComponent(PipelineSnapshot.snapshotFilename))
        try disconnectFolder()
        let pc = makeController()
        pc.ensureQueue()
        XCTAssertEqual(pc.queue.namingDataOutOfReach, [job.id], "test premise")
        let built = pc.queue

        try connectFolder()
        try SpeakerNamingStore(outputDir: chosen).save(.init(
            jobID: job.id, meetingTitle: "Standup", mapping: [:], speakingTimes: [:], embeddings: [:],
            audioPath: nil, segments: [], participants: [], isDualSource: false,
        ), slug: "standup")
        await pc.volumeWasMounted()

        XCTAssertNotIdentical(pc.queue, built)
        XCTAssertEqual(path(pc.queue.outputDir), path(chosen))
        XCTAssertEqual(pc.queue.pendingSpeakerNamingJobs.map(\.id), [job.id])
    }

    /// The recovery deletes raw tracks by age, and a resting tap writes none,
    /// so it may not run at a moment when something can be recording.
    func testTheReturnDoesNotRunTheStagingRecovery() async throws {
        try disconnectFolder()
        let pc = makeController()
        pc.ensureQueue()
        XCTAssertEqual(recoveries, 1, "test premise: the first queue recovers the staging folder")

        try connectFolder()
        await pc.volumeWasMounted()
        XCTAssertEqual(path(pc.queue.outputDir), path(chosen), "test premise: the queue was replaced")
        try disconnectFolder()
        try connectFolder()
        _ = try await importFile(into: pc)

        XCTAssertEqual(recoveries, 1)
    }

    /// A job whose file is on a drive that is away ends in an error the user
    /// sees. Handed to the new queue it must not vanish instead.
    func testAWaitingJobWithoutItsFileIsHandedOverToo() async throws {
        try disconnectFolder()
        let pc = makeController()
        pc.ensureQueue()
        let job = PipelineJob(
            meetingTitle: "away", appName: "File", mixPath: tmpDir.appendingPathComponent("away.wav"),
            appPath: nil, micPath: nil, micDelay: 0,
        )
        try connectFolder()
        pc.queue.enqueue(job)

        _ = await pc.waitForTerminal(jobID: job.id, maxWaitSeconds: 60, pollInterval: .milliseconds(10))

        XCTAssertEqual(path(pc.queue.outputDir), path(chosen), "test premise: the queue was replaced")
        XCTAssertEqual(pc.jobStatus(forID: job.id)?.state, .error)
    }

    // MARK: - The folder goes away during a job

    /// Runs `body` while the engine transcribes, the longest stretch of a job.
    private final class InterruptedEngine: MockEngine {
        var whileTranscribing: () throws -> Void = {}

        override func transcribeSegments(audioPath: URL, choices: TranscriptionChoices) throws -> [TimestampedSegment] {
            try whileTranscribing()
            return try super.transcribeSegments(audioPath: audioPath, choices: choices)
        }
    }

    private func importWithTheFolderGoingAway(
        and alsoDuring: @escaping () -> Void = {},
    ) async throws -> (PipelineController, JobStatusDTO) {
        let interrupted = InterruptedEngine()
        interrupted.segmentsToReturn = engine.segmentsToReturn
        interrupted.whileTranscribing = { [weak self] in
            try self?.disconnectFolder()
            alsoDuring()
        }
        let pc = makeController()
        pc.activate { interrupted }
        return try await (pc, importFile(into: pc))
    }

    func testAFinishedTranscriptIsKeptWhenTheFolderWentAwayDuringTheJob() async throws {
        let (pc, job) = try await importWithTheFolderGoingAway()

        XCTAssertEqual(transcripts(in: settings.defaultOutputDir).count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: chosen.path), "written where the drive was")
        XCTAssertTrue(job.warnings.contains(PipelineQueue.savedInAnotherFolderWarning), "\(job.warnings)")
        XCTAssertEqual(notifier.calls.count { $0.title == OutputDirectoryResolver.unavailableTitle }, 1)
        XCTAssertEqual(pc.queue.outputDir?.lastPathComponent, "chosen", "test premise: the queue was built on the chosen folder")
    }

    /// What the notice suggests: "choose another folder in Settings".
    func testAFinishedTranscriptGoesToTheFolderChosenWhileTheOldOneIsAway() async throws {
        let other = tmpDir.appendingPathComponent("other", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)

        let (_, job) = try await importWithTheFolderGoingAway { [settings] in settings?.setCustomOutputDir(other) }

        XCTAssertEqual(transcripts(in: other).count, 1)
        XCTAssertEqual(transcripts(in: settings.defaultOutputDir), [])
        XCTAssertTrue(job.warnings.contains(PipelineQueue.savedInAnotherFolderWarning), "\(job.warnings)")
    }

    func testAFinishedTranscriptGoesToTheDefaultFolderAfterAReset() async throws {
        let (_, job) = try await importWithTheFolderGoingAway { [settings] in settings?.clearCustomOutputDir() }

        XCTAssertEqual(transcripts(in: settings.defaultOutputDir).count, 1)
        XCTAssertTrue(job.warnings.contains(PipelineQueue.savedInAnotherFolderWarning), "\(job.warnings)")
    }

    /// A folder that is there is kept to the end of the run.
    func testAnotherFolderChosenDuringAJobDoesNotMoveIt() async throws {
        let other = tmpDir.appendingPathComponent("other", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let interrupted = InterruptedEngine()
        interrupted.segmentsToReturn = engine.segmentsToReturn
        interrupted.whileTranscribing = { [settings] in settings?.setCustomOutputDir(other) }
        let pc = makeController()
        pc.activate { interrupted }

        let job = try await importFile(into: pc)

        XCTAssertEqual(transcripts(in: chosen).count, 1)
        XCTAssertEqual(transcripts(in: other), [])
        XCTAssertFalse(job.warnings.contains(PipelineQueue.savedInAnotherFolderWarning), "\(job.warnings)")
    }

    func testAFolderThatCanBeMountedAgainStillGetsTheTranscript() async throws {
        mountingConnectsTheFolder()

        let (_, job) = try await importWithTheFolderGoingAway()

        XCTAssertEqual(transcripts(in: chosen).count, 1)
        XCTAssertEqual(transcripts(in: settings.defaultOutputDir), [])
        XCTAssertFalse(job.warnings.contains(PipelineQueue.savedInAnotherFolderWarning), "\(job.warnings)")
    }

    /// The cancel ends the wait too, which says nothing about the folder.
    func testAJobCancelledWhileItsFolderIsLookedForReportsNothing() async throws {
        let isMounting = OSAllocatedUnfairLock(initialState: false)
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        mount = {
            isMounting.withLock { $0 = true }
            gate.wait()
        }
        let interrupted = InterruptedEngine()
        interrupted.segmentsToReturn = engine.segmentsToReturn
        interrupted.whileTranscribing = { [weak self] in try self?.disconnectFolder() }
        let pc = makeController()
        pc.activate { interrupted }
        pc.ensureQueue()
        let job = try PipelineJob(
            meetingTitle: "Sync", appName: "File", mixPath: createTestAudioFile(in: tmpDir),
            appPath: nil, micPath: nil, micDelay: 0,
        )
        pc.queue.enqueue(job)
        await waitFor(isMounting.withLock(\.self), timeout: .seconds(30))
        XCTAssertTrue(isMounting.withLock(\.self), "test premise")

        pc.queue.cancelJob(id: job.id)
        await waitFor(!pc.queue.isProcessing, timeout: .seconds(5))

        XCTAssertFalse(pc.queue.isProcessing, "test premise")
        XCTAssertEqual(notifier.calls.map(\.title), [])
    }

    /// Asking again can mean waiting again, up to three times in one job.
    func testARunAsksOnlyUntilItsFolderIsSettled() async throws {
        let queue = PipelineQueue(logDir: tmpDir, inFlightRuns: InFlightRunRegistry())
        let jobID = queue.insertJobForTesting(mixPath: tmpDir.appendingPathComponent("a.wav"), state: .transcribing)
        let folder = tmpDir.appendingPathComponent("default-output")
        var asked = 0
        queue.outputFolderStandIn = {
            asked += 1
            return OutputFolderStandIn(folder: folder, isAnotherFolder: true)
        }
        let destination = RunDestination(folder: folder)

        try await queue.settle(destination, of: jobID)
        try await queue.settle(destination, of: jobID)

        XCTAssertEqual(asked, 1)
        XCTAssertEqual(queue.job(withID: jobID)?.warnings, [], "nothing was saved elsewhere")
    }

    /// The compression looks for the recording where the run put it.
    func testARecordingSavedInAnotherFolderIsStillCompressed() async throws {
        settings.compressKeptRecordings = true
        let interrupted = InterruptedEngine()
        interrupted.segmentsToReturn = engine.segmentsToReturn
        interrupted.whileTranscribing = { [weak self] in try self?.disconnectFolder() }
        let pc = makeController()
        pc.activate { interrupted }
        pc.recordingCompaction.codecStatus = .available
        pc.ensureQueue()
        let staging = tmpDir.appendingPathComponent("log/staging", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        let mix = staging.appendingPathComponent("20260311_140000" + RecordingFileSuffix.mix)
        let samples = (0 ..< AudioConstants.targetSampleRate).map { Float(Int16(clamping: $0 % 4000)) / 32768 }
        try AudioMixer.saveWAV(samples: samples, sampleRate: AudioConstants.targetSampleRate, url: mix)
        let job = PipelineJob(meetingTitle: "Sync", appName: "Teams", mixPath: mix, appPath: nil, micPath: nil, micDelay: 0)

        pc.queue.enqueue(job)
        _ = await pc.waitForTerminal(jobID: job.id, maxWaitSeconds: 60, pollInterval: .milliseconds(10))
        let recordings = settings.defaultOutputDir.appendingPathComponent("recordings")
        func files() -> [String] {
            (try? FileManager.default.contentsOfDirectory(atPath: recordings.path)) ?? []
        }
        await waitFor(files().contains { $0.hasSuffix(".flac") }, timeout: .seconds(20))

        XCTAssertTrue(files().contains { $0.hasSuffix(".flac") }, "\(files())")
    }
}
