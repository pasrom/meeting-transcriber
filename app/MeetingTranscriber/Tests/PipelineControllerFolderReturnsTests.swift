@testable import Core
@testable import MeetingTranscriber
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

    private func connectFolder() throws {
        try FileManager.default.createDirectory(at: chosen, withIntermediateDirectories: true)
    }

    private func disconnectFolder() throws {
        try FileManager.default.removeItem(at: chosen)
    }

    private func makeController() -> PipelineController {
        var environment = IsolatedQueueEnvironment.make(logDir: tmpDir.appendingPathComponent("log", isDirectory: true))
        environment.recoverStagedRecordings = { [weak self] _ in self?.recoveries += 1 }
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

    // MARK: - The folder is back

    func testAMountedVolumeBringsTheIdleQueueBackToTheChosenFolder() throws {
        try disconnectFolder()
        let pc = makeController()
        pc.ensureQueue()
        XCTAssertEqual(path(pc.queue.outputDir), path(settings.defaultOutputDir), "test premise: the fallback folder")

        try connectFolder()
        pc.volumeWasMounted()

        XCTAssertEqual(path(pc.queue.outputDir), path(chosen))
    }

    func testAMountedVolumeWithoutTheFolderLeavesTheQueueAlone() throws {
        try disconnectFolder()
        let pc = makeController()
        pc.ensureQueue()
        let built = pc.queue

        pc.volumeWasMounted()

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
            pc.volumeWasMounted()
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
        pc.volumeWasMounted()
        _ = try await importFile(into: pc)

        XCTAssertIdentical(pc.queue, built)
    }

    /// The recovery deletes raw tracks by age, and a resting tap writes none,
    /// so it may not run at a moment when something can be recording.
    func testTheReturnDoesNotRunTheStagingRecovery() async throws {
        try disconnectFolder()
        let pc = makeController()
        pc.ensureQueue()
        XCTAssertEqual(recoveries, 1, "test premise: the first queue recovers the staging folder")

        try connectFolder()
        pc.volumeWasMounted()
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
}
