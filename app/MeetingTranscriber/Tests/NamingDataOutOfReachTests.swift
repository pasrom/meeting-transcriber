@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline
@testable import ProtocolGen
@testable import SpeechProcessing
import ViewInspector
import XCTest

/// A meeting that waits for speaker names, restored while the folder with its
/// speaker data is away: it keeps waiting and comes back with the drive. Only
/// data that is really gone ends the wait.
@MainActor
final class NamingDataOutOfReachTests: XCTestCase {
    // swiftlint:disable implicitly_unwrapped_optional
    private var tmpDir: URL!
    private var share: URL!
    private var settings: AppSettings!
    private var notifier: RecordingNotifier!
    // swiftlint:enable implicitly_unwrapped_optional

    override func setUp() async throws {
        try await super.setUp()
        tmpDir = try makeTempDirectory(prefix: "naming_out_of_reach")
        share = tmpDir.appendingPathComponent("share", isDirectory: true)
        notifier = RecordingNotifier()
        let suite = "NamingDataOutOfReachTests-\(getpid())-\(UUID().uuidString)"
        settings = try AppSettings(
            defaults: XCTUnwrap(DefaultsSuite.open(suite)),
            defaultOutputDir: tmpDir.appendingPathComponent("output", isDirectory: true),
        )
        settings.autoOpenSpeakerNaming = false
        addTeardownBlock { DefaultsSuite.remove(suite) }
    }

    override func tearDown() async throws {
        if let tmpDir { try? FileManager.default.removeItem(at: tmpDir) }
        try await super.tearDown()
    }

    /// A watch start builds the queue with the drive away. The wait being long
    /// over changes nothing: there are no names to accept.
    func testAMeetingWhoseFolderIsAwayKeepsWaitingAndSaysWhy() throws {
        var job = waitingJob()
        job.namingStartedAt = Date(timeIntervalSinceNow: -30 * 24 * 3600)
        try save([job])
        let pc = makeController()

        pc.rebuild()

        XCTAssertEqual(pc.queue.jobs.map(\.state), [.speakerNamingPending])
        XCTAssertEqual(pc.queue.jobs.first?.warnings, [PipelineQueue.namingDataOutOfReachWarning])
        XCTAssertEqual(notifier.calls.map(\.title), [], "neither finished nor on offer")
        XCTAssertNoThrow(try menu(of: pc.queue).inspect().find(text: PipelineQueue.namingDataOutOfReachWarning))
    }

    /// The naming window shows the first waiting job; one without its data
    /// would hide the one that can be named.
    func testAMeetingThatCanBeNamedIsNotHiddenByOneThatCannot() throws {
        let away = waitingJob()
        let here = waitingJob(in: settings.effectiveOutputDir)
        try save([away, here])
        try storeNamingData(of: here, in: settings.effectiveOutputDir)
        let pc = makeController()

        pc.rebuild()

        XCTAssertEqual(pc.queue.jobs.count, 2, "test premise")
        XCTAssertEqual(pc.queue.pendingSpeakerNamingJobs.map(\.id), [here.id])
        XCTAssertEqual(pc.queue.speakerNamingData(forJobID: nil)?.jobID, here.id)
    }

    func testTheMeetingComesBackWhenItsDriveIsMounted() async throws {
        let job = waitingJob()
        try save([job])
        let pc = makeController()
        pc.rebuild()
        let before = pc.queue

        await pc.volumeWasMounted()
        XCTAssertEqual(pc.queue.pendingSpeakerNamingJobs.map(\.id), [], "another volume")
        XCTAssertIdentical(pc.queue, before)

        try storeNamingData(of: job, in: share)
        await pc.volumeWasMounted()

        XCTAssertEqual(pc.queue.pendingSpeakerNamingJobs.map(\.id), [job.id])
        XCTAssertNotNil(pc.queue.speakerNamingData(forJobID: job.id))
        XCTAssertEqual(pc.queue.jobs.first?.warnings, [])
        XCTAssertEqual(notifier.calls.map(\.title), ["Name Speakers"])
        XCTAssertIdentical(pc.queue, before, "it writes to the right folder already")
    }

    /// A second meeting that waits with its data in memory keeps the queue.
    func testTheMeetingComesBackInAQueueThatCannotBeReplaced() async throws {
        let away = waitingJob()
        let here = waitingJob(in: settings.effectiveOutputDir)
        try save([away, here])
        try storeNamingData(of: here, in: settings.effectiveOutputDir)
        let pc = makeController()
        pc.rebuild()
        let before = pc.queue

        try storeNamingData(of: away, in: share)
        await pc.volumeWasMounted()

        XCTAssertIdentical(pc.queue, before)
        XCTAssertEqual(pc.queue.pendingSpeakerNamingJobs.map(\.id), [away.id, here.id])
        XCTAssertEqual(notifier.calls.count, 2, "each is announced once")
    }

    /// The wait of a meeting whose window is open may run out meanwhile.
    func testAMountDoesNotEndTheWaitOfAMeetingThatCanBeNamed() async throws {
        settings.staleNamingTimeout = .never
        let away = waitingJob()
        var here = waitingJob(in: settings.effectiveOutputDir)
        here.namingStartedAt = Date(timeIntervalSinceNow: -30 * 24 * 3600)
        try save([away, here])
        try storeNamingData(of: here, in: settings.effectiveOutputDir)
        let pc = makeController()
        pc.rebuild()
        settings.staleNamingTimeout = .oneDay

        await pc.volumeWasMounted()

        XCTAssertEqual(pc.queue.pendingSpeakerNamingJobs.map(\.id), [here.id])
    }

    /// Mounting some other volume must not build a queue on the default folder.
    func testAMountDoesNotReplaceTheQueueWhileTheChosenFolderIsAway() async throws {
        let job = waitingJob()
        try save([job])
        settings.customOutputDirBookmark = Data([0xDE, 0xAD, 0xBE, 0xEF]) // never resolves
        let pc = makeController()
        pc.rebuild()
        let before = pc.queue
        try storeNamingData(of: job, in: share)

        await pc.volumeWasMounted()

        XCTAssertIdentical(pc.queue, before)
        XCTAssertEqual(pc.queue.pendingSpeakerNamingJobs.map(\.id), [job.id], "read by the queue in use")
    }

    /// Its data was never read, so a new watch start loses nothing by
    /// replacing the queue, and must not lose the meeting either.
    func testAWatchStartReplacesTheQueueAndKeepsTheMeeting() throws {
        let job = waitingJob()
        try save([job])
        let pc = makeController()
        pc.rebuild()
        let before = pc.queue

        pc.rebuild()

        XCTAssertNotIdentical(pc.queue, before)
        XCTAssertEqual(pc.queue.jobs.map(\.state), [.speakerNamingPending])
        XCTAssertEqual(pc.queue.namingDataOutOfReach, [job.id])
    }

    /// A folder that never comes back: deleted, or no longer granted to the
    /// sandboxed app after another one was chosen.
    func testTheUserCanFinishAMeetingWhoseFolderStaysAway() throws {
        settings.protocolProvider = .openAICompatible
        var job = waitingJob()
        job.transcriptPath = share.appendingPathComponent("protocols/\(slug(job)).txt")
        try save([job])
        let pc = makeController()
        pc.rebuild()
        let menu = try menu(of: pc.queue).inspect()
        XCTAssertThrowsError(try menu.find(button: "Name Speakers"), "there is nothing to name yet")

        try menu.find(button: "Finish Without Names").tap()

        XCTAssertEqual(pc.queue.jobs.map(\.state), [.done])
        XCTAssertEqual(pc.queue.jobs.first?.warnings, [PipelineQueue.namingDataGivenUpWarning])
        XCTAssertEqual(pc.queue.jobsWithRetryableMeetingNotes.map(\.id), [job.id], "once the folder is back")
        XCTAssertEqual(pc.queue.namingDataOutOfReach, [])
    }

    func testAMeetingWithItsDataIsStillNamedFromTheMenu() throws {
        let job = waitingJob()
        try save([job])
        try storeNamingData(of: job, in: share)
        let pc = makeController()
        pc.rebuild()

        let menu = try menu(of: pc.queue).inspect()

        XCTAssertNoThrow(try menu.find(button: "Name Speakers"))
        XCTAssertThrowsError(try menu.find(button: "Finish Without Names"))
        pc.queue.finishWithoutSpeakerNames(id: job.id)
        XCTAssertEqual(pc.queue.jobs.map(\.state), [.speakerNamingPending], "not for one that can be named")
    }

    /// Every watch start replaces the queue, and nothing is new to save then.
    func testTakingOverAWaitingMeetingWritesNothing() async throws {
        try save([waitingJob()])
        let pc = makeController()
        pc.rebuild()
        await pc.queue.awaitSnapshotFlush()
        let file = tmpDir.appendingPathComponent(PipelineSnapshot.snapshotFilename)
        try FileManager.default.removeItem(at: file)

        pc.rebuild()
        await pc.queue.awaitSnapshotFlush()

        XCTAssertEqual(pc.queue.namingDataOutOfReach.count, 1, "test premise")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    // MARK: - Data that is gone

    /// The notes were waiting for the names, and used to be dropped silently.
    func testAMeetingWhoseDataIsGoneFinishesAndOffersItsNotes() throws {
        let (queue, job) = try restoreWithoutData(generator: MockProtocolGen())

        XCTAssertEqual(queue.jobs.first?.state, .done)
        XCTAssertEqual(queue.jobsWithRetryableMeetingNotes.map(\.id), [job.id])
        XCTAssertEqual(queue.jobs.first?.warnings.contains(PipelineQueue.namingDataLostWarning), true)
    }

    /// From another version, or damaged: waiting does not mend it.
    func testAMeetingWhoseDataCannotBeDecodedFinishes() throws {
        let job = waitingJob()
        try save([job])
        try storeNamingData(of: job, in: share)
        let file = share.appendingPathComponent("recordings/\(slug(job))\(SpeakerNamingStore.namingJSONSuffix)")
        try Data("{".utf8).write(to: file)
        let pc = makeController()

        pc.rebuild()

        XCTAssertEqual(pc.queue.namingDataOutOfReach, [])
        XCTAssertEqual(pc.queue.pendingSpeakerNamingJobs.map(\.id), [])
    }

    func testWithoutANotesProviderNothingIsOffered() throws {
        let (queue, _) = try restoreWithoutData(generator: nil)

        XCTAssertEqual(queue.jobs.first?.state, .done)
        XCTAssertEqual(queue.jobsWithRetryableMeetingNotes.map(\.id), [])
    }

    // MARK: - Fixture

    private func restoreWithoutData(generator: MockProtocolGen?) throws -> (PipelineQueue, PipelineJob) {
        let protocols = share.appendingPathComponent("protocols", isDirectory: true)
        try FileManager.default.createDirectory(at: protocols, withIntermediateDirectories: true)
        var job = waitingJob()
        let transcript = protocols.appendingPathComponent("\(slug(job)).txt")
        try Data("[Speaker A] Hello".utf8).write(to: transcript)
        job.transcriptPath = transcript
        try save([job])
        let queue = PipelineQueue(
            engine: MockEngine(), diarizationFactory: { MockDiarization() }, protocolGeneratorFactory: { generator },
            outputDir: share, logDir: tmpDir, stagingDir: tmpDir.appendingPathComponent("staging"),
            inFlightRuns: InFlightRunRegistry(),
        )
        queue.loadSnapshot()
        return (queue, job)
    }

    private func makeController() -> PipelineController {
        let pc = PipelineController(
            settings: settings, notifier: notifier, queueEnvironment: IsolatedQueueEnvironment.make(logDir: tmpDir),
        )
        let engine = MockEngine()
        pc.activate { engine }
        return pc
    }

    private func menu(of queue: PipelineQueue) -> MenuBarView {
        MenuBarView(
            status: nil, isWatching: false, pipelineQueue: queue, updateChecker: nil,
            onStartStop: {}, onRecordApp: {}, onRecordMicrophone: {}, noMic: false,
            manualRecordingPendingOrActive: false, onStopManualRecording: nil,
            onOpenProtocol: { _ in }, onOpenProtocolsFolder: {}, onOpenSettings: {}, onNameSpeakers: nil,
            onProcessFiles: {}, onDismissJob: { _ in }, onQuit: {},
        )
    }

    // MARK: - The folder goes away during the run

    /// Away only once the naming data is on it: the recording, its tracks and
    /// the transcript are saved in another folder. The naming data goes there
    /// too, or the meeting would wait for a drive it no longer needs.
    func testNamingDataFollowsARunThatMovesToAnotherFolderAfterItWasSaved() async throws {
        let job = try await runWithTheFolderGoingAwayAfterTheNamingData()

        let relaunched = relaunch()

        XCTAssertEqual(relaunched.pendingSpeakerNamingJobs.map(\.id), [job.id])
        XCTAssertEqual(relaunched.namingDataOutOfReach, [])
        try assertSamplesCanBePlayed(relaunched.speakerNamingDataByJob[job.id])
    }

    func testTheNewerCopyWinsWhenTheOldFolderIsBackAndBothGoOnceTheNamesAreSettled() async throws {
        let job = try await runWithTheFolderGoingAwayAfterTheNamingData()
        try reconnectShare()
        let runSlug = try XCTUnwrap(job.namingSlug)
        try storeNamingData(of: job, in: share, slug: runSlug, title: "older copy")

        let relaunched = relaunch()

        XCTAssertEqual(relaunched.speakerNamingDataByJob[job.id]?.meetingTitle, "Standup")
        XCTAssertEqual(relaunched.namingDataOutOfReach, [])
        XCTAssertEqual(relaunched.jobs.first?.warnings, job.warnings)
        try assertSamplesCanBePlayed(relaunched.speakerNamingDataByJob[job.id])
        relaunched.completeSpeakerNaming(jobID: job.id, result: .skipped, source: .dialog)
        XCTAssertFalse(exists(namingFile(runSlug, in: share)))
        XCTAssertFalse(exists(namingFile(runSlug, in: other)))
    }

    /// Only the old copy is left then. It fits the transcript, and its audio
    /// lies in the new folder under the same names.
    func testACopyThatCouldNotFollowPlaysItsSamplesFromTheNewFolder() async throws {
        let job = try await runWithTheFolderGoingAwayAfterTheNamingData(blockingTheCopy: true)
        let runSlug = try XCTUnwrap(job.namingSlug)
        XCTAssertFalse(exists(namingFile(runSlug, in: other)), "test premise: the copy could not be saved")
        try reconnectShare()

        let relaunched = relaunch()

        XCTAssertEqual(relaunched.pendingSpeakerNamingJobs.map(\.id), [job.id])
        try assertSamplesCanBePlayed(relaunched.speakerNamingDataByJob[job.id])
        relaunched.completeSpeakerNaming(jobID: job.id, result: .skipped, source: .dialog)
        XCTAssertFalse(exists(namingFile(runSlug, in: share)), "names and voices stayed on the drive")
    }

    private var other: URL {
        tmpDir.appendingPathComponent("output", isDirectory: true)
    }

    private var unplugged: URL {
        tmpDir.appendingPathComponent("unplugged", isDirectory: true)
    }

    private func reconnectShare() throws {
        try FileManager.default.moveItem(at: unplugged, to: share)
    }

    private func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    private func namingFile(_ slug: String, in folder: URL) -> URL {
        folder.appendingPathComponent("recordings/\(slug)\(SpeakerNamingStore.namingJSONSuffix)")
    }

    /// Ends with the meeting waiting for its names and saved for a relaunch.
    private func runWithTheFolderGoingAwayAfterTheNamingData(blockingTheCopy: Bool = false) async throws -> PipelineJob {
        let diarizer = MockDiarization()
        diarizer.onRun = { call in
            diarizer.resultToReturn = DiarizationResult(
                segments: [.init(start: 0, end: 5, speaker: "SPEAKER_0")], speakingTimes: ["SPEAKER_0": 5],
                autoNames: [:], embeddings: ["SPEAKER_0": call == 1 ? [1, 0, 0] : [0, 1, 0]],
            )
        }
        let queue = makeRunQueue(diarizer: diarizer, output: share)
        queue.outputFolderStandIn = { [weak self] in
            guard let self, let job = queue.jobs.first, queue.speakerNamingDataByJob[job.id] != nil else { return nil }
            try? FileManager.default.moveItem(at: share, to: unplugged)
            if blockingTheCopy, let slug = job.namingSlug {
                // A folder under the file's name.
                try? FileManager.default.createDirectory(at: namingFile(slug, in: other), withIntermediateDirectories: true)
            }
            return .init(folder: other, isAnotherFolder: true)
        }
        try queue.enqueue(PipelineJob(
            meetingTitle: "Standup", appName: "Teams", mixPath: createTestAudioFile(in: tmpDir),
            appPath: createTestAudioFile(in: tmpDir),
            micPath: createTestAudioFile(in: tmpDir), micDelay: 0,
        ))
        await queue.awaitProcessing()
        let job = try XCTUnwrap(queue.jobs.first)
        XCTAssertEqual(job.state, .speakerNamingPending, "test premise")
        XCTAssertFalse(exists(share), "test premise: the drive went away")
        XCTAssertTrue(try exists(namingFile(XCTUnwrap(job.namingSlug), in: unplugged)), "test premise: the naming data was on it")
        try assertSamplesCanBePlayed(queue.speakerNamingDataByJob[job.id])
        try save(queue.jobs)
        return job
    }

    private func relaunch() -> PipelineQueue {
        let queue = makeRunQueue(diarizer: MockDiarization(), output: other)
        queue.loadSnapshot()
        return queue
    }

    private func assertSamplesCanBePlayed(
        _ data: PipelineQueue.SpeakerNamingData?, file: StaticString = #filePath, line: UInt = #line,
    ) throws {
        let data = try XCTUnwrap(data, file: file, line: line)
        let sources = data.segments.flatMap { data.sampleSources(for: $0) }
        XCTAssertEqual(Set(sources.map(\.url)).count, 3, "the app track, the microphone track and the mix", file: file, line: line)
        for source in sources {
            XCTAssertTrue(FileManager.default.fileExists(atPath: source.url.path), source.url.path, file: file, line: line)
        }
    }

    private func makeRunQueue(diarizer: MockDiarization, output: URL) -> PipelineQueue {
        let engine = MockEngine()
        engine.segmentsToReturn = [.init(start: 0, end: 5, text: "spoken")]
        return PipelineQueue(
            engine: engine, diarizationFactory: { diarizer }, protocolGeneratorFactory: { nil },
            outputDir: output, logDir: tmpDir, stagingDir: tmpDir.appendingPathComponent("staging", isDirectory: true),
            diarizeEnabled: true, autoOpenSpeakerNaming: { false }, inFlightRuns: InFlightRunRegistry(),
        )
    }

    private func slug(_ job: PipelineJob) -> String {
        "standup_\(job.shortID)"
    }

    private func waitingJob(in folder: URL? = nil) -> PipelineJob {
        var job = PipelineJob(
            meetingTitle: "Standup", appName: "Teams", mixPath: nil, appPath: nil, micPath: nil, micDelay: 0,
        )
        job.state = .speakerNamingPending
        job.namingSlug = slug(job)
        job.recordSidecarOutputDir(folder ?? share)
        return job
    }

    private func save(_ jobs: [PipelineJob]) throws {
        try JSONEncoder().encode(jobs).write(to: tmpDir.appendingPathComponent(PipelineSnapshot.snapshotFilename))
    }

    private func storeNamingData(
        of job: PipelineJob, in folder: URL, slug: String? = nil, title: String = "Standup",
    ) throws {
        let data = PipelineQueue.SpeakerNamingData(
            jobID: job.id, meetingTitle: title, mapping: [:], speakingTimes: [:], embeddings: [:],
            audioPath: nil, segments: [], participants: [], isDualSource: false,
        )
        try SpeakerNamingStore(outputDir: folder).save(data, slug: slug ?? self.slug(job))
    }
}
