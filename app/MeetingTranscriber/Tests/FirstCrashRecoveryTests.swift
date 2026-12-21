@testable import Audio
@testable import MeetingTranscriber
@testable import Pipeline
import XCTest

/// The staging recovery production runs on a queue build, on an install that
/// has no processed-recordings ledger yet: the state of a fresh install until
/// its first job ends.
///
/// The one-time migration that creates the ledger marks every mix in staging as
/// processed. When it ran in the orphan scan, after the crash re-mix, it marked
/// the mix the re-mix had just written, and the crashed recording was never
/// queued. Driven through `QueueEnvironment.production` on a queue built over
/// temp folders, so the migration, the re-mix and the scan run in the order and
/// on the folders production uses, and never touch the app's own data.
@MainActor
final class FirstCrashRecoveryTests: XCTestCase {
    private let crashedStem = "20260311_140000"

    private func makeQueue(staging: URL, logDir: URL) throws -> PipelineQueue {
        try PipelineQueue(
            engine: MockEngine(),
            diarizationFactory: { MockDiarization() },
            protocolGeneratorFactory: { nil },
            outputDir: makeTempDirectory(prefix: "FirstCrashOutput"),
            logDir: logDir,
            stagingDir: staging,
        )
    }

    /// The adopted job runs on the mock engine; it ends, and its snapshot
    /// write lands, before teardown deletes the folders it writes into.
    /// Called after the assertions, so they read the job list as adopted.
    private func drain(_ queue: PipelineQueue) async {
        await queue.awaitProcessing()
        await queue.awaitSnapshotFlush()
    }

    /// Runs the production staging recovery on `queue` and waits until the
    /// orphan scan has queued a job, or for `timeout`.
    private func recoverAndWaitForAJob(on queue: PipelineQueue, timeout: Duration = .seconds(10)) async throws {
        let recover = try XCTUnwrap(PipelineController.QueueEnvironment.production.recoverStagedRecordings)
        recover(queue)
        await waitFor({ !queue.jobs.isEmpty }, timeout: timeout)
    }

    func testACrashedRecordingIsQueuedWhenNoLedgerExistsYet() async throws {
        let staging = try makeTempDirectory(prefix: "FirstCrashStaging")
        let logDir = try makeTempDirectory(prefix: "FirstCrashLog")
        try makeCrashedRecording(stem: crashedStem, in: staging)
        let queue = try makeQueue(staging: staging, logDir: logDir)
        let ledger = queue.processedLedger
        XCTAssertFalse(FileManager.default.fileExists(atPath: ledger.path.path), "test premise: no ledger yet")

        try await recoverAndWaitForAJob(on: queue)

        XCTAssertEqual(
            queue.jobs.map(\.meetingTitle), ["Recovered Recording (\(crashedStem))"],
            "the re-mixed crash was not queued; the ledger holds \(ledger.load().sorted())",
        )
        await drain(queue)
    }

    /// The migration still does its job: a mix that was in staging before the
    /// ledger existed is taken as processed, and only the crash is queued.
    func testAMixFromBeforeTheLedgerStaysProcessedBesideTheCrash() async throws {
        let staging = try makeTempDirectory(prefix: "FirstCrashStagingOld")
        let logDir = try makeTempDirectory(prefix: "FirstCrashLogOld")
        try makeCrashedRecording(stem: crashedStem, in: staging)
        let oldMix = staging.appendingPathComponent("20260310_100000" + RecordingFileSuffix.mix)
        try AudioMixer.saveWAV(samples: [Float](repeating: 0.2, count: 16000), sampleRate: 16000, url: oldMix)

        let queue = try makeQueue(staging: staging, logDir: logDir)
        try await recoverAndWaitForAJob(on: queue)

        XCTAssertEqual(queue.jobs.map(\.meetingTitle), ["Recovered Recording (\(crashedStem))"])
        XCTAssertEqual(
            queue.processedLedger.load().filter { $0.hasSuffix(oldMix.lastPathComponent) },
            [oldMix.standardizedFileURL.path],
            "the mix from before the ledger was not seeded as processed",
        )
        await drain(queue)
    }
}
