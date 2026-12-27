@testable import Audio
@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline
@testable import SpeechProcessing
import XCTest

/// A queue `rebuild()` replaced writes nothing more to the snapshot file.
///
/// One writer per file orders the writes by when they were saved, so a save
/// from the replaced queue that is made after the replacement wins over the
/// active queue's state: the replaced queue holds the list it had at the
/// swap, and saving it puts that list back on disk. Work that outlives the
/// swap does exactly that: the staging recovery a queue starts when it is
/// built holds that queue until its scan returns, then enqueues what it found
/// and saves.
@MainActor
final class PipelineQueueRetirementTests: XCTestCase {
    // swiftlint:disable implicitly_unwrapped_optional
    private var tmpDir: URL!
    private var settings: AppSettings!
    // swiftlint:enable implicitly_unwrapped_optional

    override func setUp() async throws {
        try await super.setUp()
        tmpDir = try makeTempDirectory(prefix: "PipelineQueueRetirementTests")
        let suite = "PipelineQueueRetirementTests-\(getpid())-\(UUID().uuidString)"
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

    /// A controller that has built a queue itself and then replaced it, so
    /// the second build adopts from the first as production does.
    private func makeControllerAfterAReplacement() -> (PipelineController, replaced: PipelineQueue) {
        let controller = PipelineController(
            settings: settings,
            notifier: RecordingNotifier(),
            queueEnvironment: IsolatedQueueEnvironment.make(logDir: tmpDir),
        )
        controller.activate { MockEngine() }
        controller.rebuild()
        let replaced = controller.queue
        controller.rebuild()
        XCTAssertNotIdentical(controller.queue, replaced, "test premise: the second rebuild replaced the queue")
        return (controller, replaced)
    }

    private func makeFailedJob(title: String) -> PipelineJob {
        var job = PipelineJob(
            meetingTitle: title, appName: "Microsoft Teams",
            mixPath: nil, appPath: nil, micPath: nil, micDelay: 0,
        )
        job.state = .error
        return job
    }

    func testASaveFromTheReplacedQueueAfterTheReplacementDoesNotOverwriteTheActiveState() async throws {
        let (controller, replaced) = makeControllerAfterAReplacement()
        let active = makeFailedJob(title: "Imported After The Rebuild")
        controller.queue.insertJobForTesting(active)
        controller.queue.saveSnapshot()

        // What the replaced queue's late work does: change its own list, save.
        replaced.insertJobForTesting(makeFailedJob(title: "Late Work On The Replaced Queue"))
        replaced.saveSnapshot()
        await controller.queue.awaitSnapshotFlush()

        let onDisk = try XCTUnwrap(try PipelineSnapshot.load(from: tmpDir))
        XCTAssertEqual(
            onDisk.map(\.meetingTitle), [active.meetingTitle],
            "the replaced queue's save put its stale list over the active queue's",
        )
    }

    /// The recovery the replaced queue started finds an orphan only after the
    /// swap. It belongs on the active queue, once: that one's own recovery can
    /// find the same file, and taken by the replaced queue it would be
    /// processed on a queue nobody sees.
    func testTheReplacedQueuesRecoveryHandsItsFindsToTheActiveQueueOnce() async throws {
        let (controller, replaced) = makeControllerAfterAReplacement()
        let staging = try makeTempDirectory(prefix: "retired_recovery")
        let orphan = try writeOrphan(in: staging)

        await replaced.recoverOrphanedRecordings(recordingsDir: staging)
        await controller.queue.recoverOrphanedRecordings(recordingsDir: staging)
        await controller.queue.awaitSnapshotFlush()

        XCTAssertEqual(replaced.jobs.count, 0, "the replaced queue took on an orphan after the replacement")
        XCTAssertEqual(controller.queue.jobs.compactMap(\.mixPath?.lastPathComponent), [orphan.lastPathComponent])
        XCTAssertEqual(
            try PipelineSnapshot.load(from: tmpDir)?.map(\.id), controller.queue.jobs.map(\.id),
            "the replaced queue saved after the replacement",
        )
    }

    /// A folder-change rebuild runs no staging recovery (a recording may be
    /// running), so nobody but the replaced queue's scan finds this orphan
    /// before the next watch start.
    func testAfterAFolderChangeRebuildTheReplacedQueuesFindsAreTakenAtOnce() async throws {
        let controller = PipelineController(
            settings: settings,
            notifier: RecordingNotifier(),
            queueEnvironment: IsolatedQueueEnvironment.make(logDir: tmpDir),
        )
        controller.activate { MockEngine() }
        controller.rebuild()
        let replaced = controller.queue
        controller.rebuild(recoversStagedRecordings: false)
        XCTAssertNotIdentical(controller.queue, replaced, "test premise: the folder-change rebuild replaced the queue")
        let staging = try makeTempDirectory(prefix: "retired_folder_change")
        let orphan = try writeOrphan(in: staging)

        await replaced.recoverOrphanedRecordings(recordingsDir: staging)

        XCTAssertEqual(replaced.jobs.count, 0)
        XCTAssertEqual(controller.queue.jobs.compactMap(\.mixPath?.lastPathComponent), [orphan.lastPathComponent])
    }

    /// Its successor has the job, and would run it a second time.
    func testAJobHeldBeforeItsStartDoesNotStartOnTheReplacedQueue() async throws {
        let (controller, _) = makeControllerAfterAReplacement()
        let queue = controller.queue
        let (held, release) = AsyncStream.makeStream(of: Void.self)
        queue.beforeNextJob = { Task { for await _ in held {} } }
        try queue.enqueue(PipelineJob(
            meetingTitle: "held", appName: "File", mixPath: createTestAudioFile(in: tmpDir),
            appPath: nil, micPath: nil, micDelay: 0,
        ))
        XCTAssertTrue(queue.isHoldingJobs, "test premise")

        queue.retire()
        release.finish()
        await waitFor(!queue.isHoldingJobs, timeout: .seconds(5))

        XCTAssertFalse(queue.isHoldingJobs, "test premise")
        XCTAssertFalse(queue.isProcessing)
        XCTAssertEqual(queue.jobs.map(\.state), [.waiting])
    }

    func testTheSuccessorTakesTheJobsInTheirOrder() throws {
        let replaced = PipelineQueue(logDir: tmpDir, inFlightRuns: InFlightRunRegistry())
        let audio = try createTestAudioFile(in: tmpDir)
        let ids = [
            replaced.insertJobForTesting(mixPath: tmpDir.appendingPathComponent("gone.wav"), state: .waiting),
            replaced.insertJobForTesting(mixPath: audio, state: .error),
            replaced.insertJobForTesting(mixPath: audio, state: .waiting),
        ]
        let next = PipelineQueue(logDir: tmpDir, inFlightRuns: InFlightRunRegistry())
        // Held, so that nothing starts here.
        let (held, release) = AsyncStream.makeStream(of: Void.self)
        defer { release.finish() }
        next.beforeNextJob = { Task { for await _ in held {} } }

        next.adoptJobs(of: replaced)

        XCTAssertEqual(next.jobs.map(\.id), ids)
        next.jobs = []
    }

    private func writeOrphan(in staging: URL) throws -> URL {
        let orphan = staging.appendingPathComponent("20260311_140000_mix.wav")
        try AudioMixer.saveWAV(samples: [Float](repeating: 0.1, count: 1600), sampleRate: 16000, url: orphan)
        return orphan
    }
}
