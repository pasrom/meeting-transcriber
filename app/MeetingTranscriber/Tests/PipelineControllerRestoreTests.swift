@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline
@testable import SpeechProcessing
import XCTest

/// Signals a rebuilt queue raises while it restores its jobs, observed through
/// `PipelineController.rebuild()`, the only way production restores. The
/// queue-level tests set a callback before calling `loadSnapshot()` directly,
/// which production never does, so they cannot see a callback installed late.
@MainActor
final class PipelineControllerRestoreTests: XCTestCase {
    // swiftlint:disable implicitly_unwrapped_optional
    private var tmpDir: URL!
    /// Settings over a per-test `UserDefaults` suite, never `.standard`.
    private var settings: AppSettings!
    // swiftlint:enable implicitly_unwrapped_optional

    override func setUp() async throws {
        try await super.setUp()
        tmpDir = try makeTempDirectory(prefix: "PipelineControllerRestoreTests")
        let suite = "PipelineControllerRestoreTests-\(getpid())-\(UUID().uuidString)"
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

    /// A job left waiting for names, restored with auto-open off: no window
    /// opens, so the notification is the only prompt it gets, and it is raised
    /// from inside the restore.
    func testARebuildAnnouncesARestoredPendingJobWhenAutoOpenIsOff() throws {
        settings.autoOpenSpeakerNaming = false
        let job = try writePendingSnapshot(withNamingData: true)
        let notifier = RecordingNotifier()
        let pc = makeRestoringController(notifier: notifier)

        pc.rebuild()

        XCTAssertEqual(pc.queue.pendingSpeakerNamingJobs.map(\.id), [job.id], "test premise: the job is restored pending")
        XCTAssertEqual(notifier.calls.map(\.title), ["Name Speakers"])
    }

    /// A restored pending job whose naming data is gone from a folder that is
    /// there is finished through the normal transition, which is what reports a
    /// finished meeting.
    func testARebuildReportsAJobTheRestoreFinishes() throws {
        try FileManager.default.createDirectory(at: settings.effectiveOutputDir, withIntermediateDirectories: true)
        let job = try writePendingSnapshot(withNamingData: false)
        let notifier = RecordingNotifier()
        let pc = makeRestoringController(notifier: notifier)

        pc.rebuild()

        XCTAssertEqual(pc.queue.jobs.first { $0.id == job.id }?.state, .done, "test premise: the restore finishes the job")
        XCTAssertEqual(notifier.calls.map(\.title), ["Transcript Saved"])
    }

    // MARK: - At launch

    /// Before anything else builds a queue, a meeting waiting for names has to
    /// be there: with automatic watching off, nothing else would show it.
    func testALaunchBringsBackAMeetingWaitingForNames() throws {
        settings.autoOpenSpeakerNaming = false
        let job = try writePendingSnapshot(withNamingData: true)
        let notifier = RecordingNotifier()
        let pc = makeRestoringController(notifier: notifier)

        pc.restoreSavedJobsAtLaunch()

        XCTAssertEqual(pc.queue.pendingSpeakerNamingJobs.map(\.id), [job.id])
        XCTAssertEqual(notifier.calls.map(\.title), ["Name Speakers"])
    }

    func testALaunchBringsBackAFailedJob() throws {
        var job = PipelineJob(
            meetingTitle: "Standup", appName: "Teams", mixPath: nil, appPath: nil, micPath: nil, micDelay: 0,
        )
        job.state = .error
        job.error = "Empty transcript"
        try writeSnapshot([job])
        let pc = makeRestoringController(notifier: RecordingNotifier())

        pc.restoreSavedJobsAtLaunch()

        XCTAssertEqual(pc.queue.jobs.map(\.id), [job.id])
    }

    /// The chosen folder is on a drive that is not mounted yet. A queue built
    /// now would keep the fallback folder, and the restore would take the
    /// meeting for finished, its naming data being out of sight.
    func testALaunchWaitsForTheChosenOutputFolder() throws {
        let chosen = tmpDir.appendingPathComponent("chosen", isDirectory: true)
        try FileManager.default.createDirectory(at: chosen, withIntermediateDirectories: true)
        settings.setCustomOutputDir(chosen)
        XCTAssertEqual(settings.effectiveOutputDir.lastPathComponent, "chosen", "test premise")
        settings.autoOpenSpeakerNaming = false
        let job = try writePendingSnapshot(withNamingData: true)
        let bookmark = settings.customOutputDirBookmark
        settings.customOutputDirBookmark = Data([0xDE, 0xAD, 0xBE, 0xEF]) // never resolves
        let notifier = RecordingNotifier()
        let pc = makeRestoringController(notifier: notifier)

        pc.restoreSavedJobsAtLaunch()

        XCTAssertNil(pc.queue.engine, "no queue is built")
        XCTAssertEqual(notifier.calls.map(\.title), [])
        XCTAssertEqual(try PipelineSnapshot.load(from: tmpDir)?.map(\.state), [.speakerNamingPending])

        // Mounted: the app asks again.
        settings.customOutputDirBookmark = bookmark
        pc.restoreSavedJobsAtLaunch()

        XCTAssertEqual(pc.queue.pendingSpeakerNamingJobs.map(\.id), [job.id])
    }

    /// The output folder was changed since, and the older job's folder is away.
    func testALaunchWaitsForTheFolderAWaitingMeetingIsIn() throws {
        let folder = tmpDir.appendingPathComponent("share", isDirectory: true)
        _ = try writePendingSnapshot(withNamingData: true, recordedFolder: folder)
        let pc = makeRestoringController(notifier: RecordingNotifier())

        pc.restoreSavedJobsAtLaunch()
        XCTAssertNil(pc.queue.engine)

        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        pc.restoreSavedJobsAtLaunch()
        XCTAssertNotNil(pc.queue.engine)
    }

    func testALaunchWaitsForTheFolderOfAFailedJobsAudio() throws {
        let folder = tmpDir.appendingPathComponent("share", isDirectory: true)
        let mix = folder.appendingPathComponent("standup_mix.wav")
        var job = PipelineJob(
            meetingTitle: "Standup", appName: "Teams", mixPath: mix, appPath: nil, micPath: nil, micDelay: 0,
        )
        job.state = .error
        try writeSnapshot([job])
        let pc = makeRestoringController(notifier: RecordingNotifier())

        pc.restoreSavedJobsAtLaunch()
        XCTAssertNil(pc.queue.engine)

        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data().write(to: mix)
        pc.restoreSavedJobsAtLaunch()
        XCTAssertEqual(pc.queue.jobs.map(\.id), [job.id])
    }

    /// Something else, an import say, can have built the queue first.
    func testALaunchRestoreLeavesABuiltQueueAlone() throws {
        _ = try writePendingSnapshot(withNamingData: true)
        let pc = makeRestoringController(notifier: RecordingNotifier())
        pc.ensureQueue()
        let built = pc.queue
        built.jobs.map(\.id).forEach { built.removeJob(id: $0) }

        pc.restoreSavedJobsAtLaunch()

        XCTAssertIdentical(pc.queue, built)
    }

    /// The launch restore leaves crashed recordings alone, since recovering one
    /// starts processing it. The waiting meeting then keeps the queue from being
    /// replaced, so the watch start has to run the recovery without a new queue.
    func testAWatchStartRecoversCrashedRecordingsBesideAMeetingWaitingForNames() throws {
        _ = try writePendingSnapshot(withNamingData: true)
        var recovered: [ObjectIdentifier] = []
        let pc = makeRestoringController(notifier: RecordingNotifier()) { recovered.append(ObjectIdentifier($0)) }
        pc.restoreSavedJobsAtLaunch()
        XCTAssertEqual(recovered.count, 0, "test premise: the launch restore does not recover")

        pc.rebuild()
        pc.rebuild()

        XCTAssertEqual(recovered, [ObjectIdentifier(pc.queue)], "once, into the queue in use")
    }

    /// The same for an import or a manual recording, which only ensure a queue.
    func testAnImportRecoversCrashedRecordingsAfterALaunchRestore() throws {
        _ = try writePendingSnapshot(withNamingData: true)
        var recoveries = 0
        let pc = makeRestoringController(notifier: RecordingNotifier()) { _ in recoveries += 1 }
        pc.restoreSavedJobsAtLaunch()

        pc.ensureQueue()
        pc.ensureQueue()

        XCTAssertEqual(recoveries, 1)
    }

    // MARK: - Helpers

    private func writeSnapshot(_ jobs: [PipelineJob]) throws {
        try JSONEncoder().encode(jobs).write(to: tmpDir.appendingPathComponent(PipelineSnapshot.snapshotFilename))
    }

    /// A controller that builds its queue from the snapshot in `tmpDir`, with
    /// the notifier the test reads.
    private func makeRestoringController(
        notifier: RecordingNotifier, recover: (@MainActor (PipelineQueue) -> Void)? = nil,
    ) -> PipelineController {
        var environment = IsolatedQueueEnvironment.make(logDir: tmpDir)
        environment.recoverStagedRecordings = recover
        let pc = PipelineController(settings: settings, notifier: notifier, queueEnvironment: environment)
        let engine = MockEngine()
        pc.activate { engine }
        return pc
    }

    /// A snapshot holding one job parked for speaker naming, as a quit leaves
    /// it, with or without its naming data in the controller's output folder.
    private func writePendingSnapshot(withNamingData: Bool, recordedFolder: URL? = nil) throws -> PipelineJob {
        var job = PipelineJob(
            meetingTitle: "Standup", appName: "Teams",
            mixPath: nil, appPath: nil, micPath: nil, micDelay: 0,
        )
        job.state = .speakerNamingPending
        job.namingSlug = "standup_pending"
        if let recordedFolder { job.recordSidecarOutputDir(recordedFolder) }
        try writeSnapshot([job])
        if withNamingData {
            let namingData = PipelineQueue.SpeakerNamingData(
                jobID: job.id, meetingTitle: "Standup", mapping: [:], speakingTimes: [:], embeddings: [:],
                audioPath: nil, segments: [], participants: [], isDualSource: false,
            )
            try SpeakerNamingStore(outputDir: settings.effectiveOutputDir).save(namingData, slug: "standup_pending")
        }
        return job
    }
}
