@testable import Audio
@testable import MeetingTranscriber
@testable import Pipeline
@testable import SpeechProcessing
import XCTest

/// What happens to the recording of a job that leaves the list by Dismiss or
/// the cleanup of finished jobs. In staging nothing would ever offer it again:
/// the ledger marks it processed when its job fails or finishes. Cancel is in
/// `CancelledJobWritesNothingTests`.
@MainActor
// swiftlint:disable:next attributes balanced_xctest_lifecycle
final class RemovedJobRecordingTests: XCTestCase {
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var tmpDir: URL!

    override func setUp() async throws {
        try await super.setUp()
        tmpDir = try makeTempDirectory(prefix: "removed_job_recording")
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
    }

    /// Fails its run on purpose: the state the user meets, with the ledger
    /// already holding the recording.
    func testDismissingAFailedJobMovesItsWholeRecordingToTheOutputFolder() async throws {
        let queue = makeQueue(transcribing: "")
        let job = try makeRecordedJob()
        let mix = try XCTUnwrap(job.mixPath)
        _ = try RecordingSidecar.writeTestRecordingSidecar(besideMix: mix)
        queue.enqueue(job)
        await queue.awaitProcessing()
        XCTAssertEqual(queue.jobs.first?.state, .error, "test premise")
        XCTAssertEqual(names(in: stagingDir).count, 4, "test premise: a failed job keeps its recording for Retry")

        queue.removeJob(id: job.id)
        await queue.lastRecordingRelocation?.value

        XCTAssertEqual(names(in: stagingDir), [], "the dismissed recording stayed out of sight")
        let suffixes = [
            RecordingFileSuffix.mix, RecordingFileSuffix.app, RecordingFileSuffix.mic,
            RecordingSidecar.recordingFilenameSuffix,
        ]
        XCTAssertEqual(names(in: recordingsDir), suffixes.map { job.artifactStem + $0 }.sorted())
        XCTAssertTrue(queue.processedLedger.load().contains(mix.standardizedFileURL.path))
    }

    func testDismissingWhileTheOutputFolderIsAwayLeavesTheRecordingForALaterMove() async throws {
        let queue = makeQueue()
        let mix = try stagedMix()
        queue.outputFolderIsThere = { false }
        let id = queue.insertJobForTesting(mixPath: mix, state: .error)

        queue.removeJob(id: id)
        await queue.lastRecordingRelocation?.value

        XCTAssertTrue(exists(mix))
        XCTAssertFalse(exists(recordingsDir), "the folder that is away was created anew")
        XCTAssertEqual(queue.stagingLeftovers.load().map(\.mix), [mix])
        XCTAssertEqual(queue.inFlightRuns.movingRecordings, [])
    }

    /// The cleanup of finished jobs and a second click both end here.
    func testRemovingAJobAgainChangesNothing() async throws {
        let queue = makeQueue()
        let id = try queue.insertJobForTesting(mixPath: stagedMix(), state: .error)
        queue.removeJob(id: id)
        await queue.lastRecordingRelocation?.value
        let before = names(in: recordingsDir)
        XCTAssertEqual(before.count, 1, "test premise")

        queue.removeJob(id: id)
        await queue.lastRecordingRelocation?.value

        XCTAssertEqual(names(in: recordingsDir), before)
    }

    func testDismissingLeavesARecordingAnotherJobPointsAtUntilThatOneGoesToo() async throws {
        let queue = makeQueue()
        let mix = try stagedMix()
        let first = queue.insertJobForTesting(mixPath: mix, state: .error)
        let second = queue.insertJobForTesting(mixPath: mix, state: .error)

        queue.removeJob(id: first)
        await queue.lastRecordingRelocation?.value
        XCTAssertTrue(exists(mix), "taken from the job that can still be retried")
        XCTAssertEqual(queue.stagingLeftovers.load(), [], "nobody has left it behind yet")

        queue.removeJob(id: second)
        await queue.lastRecordingRelocation?.value
        XCTAssertFalse(exists(mix))
        XCTAssertEqual(names(in: recordingsDir).count, 1)
    }

    /// A queue replaced while it worked still reads the file, and this queue
    /// has no job that says so.
    func testDismissingLeavesARecordingARunOnAnotherQueueReads() async throws {
        let runs = InFlightRunRegistry()
        let queue = makeQueue(inFlightRuns: runs)
        let mix = try stagedMix()
        XCTAssertEqual(runs.begin(jobID: UUID(), mixPath: mix), .claimed)
        let id = queue.insertJobForTesting(mixPath: mix, state: .error)

        queue.removeJob(id: id)
        await queue.lastRecordingRelocation?.value

        XCTAssertTrue(exists(mix))
    }

    func testDismissingAFailedImportLeavesTheUsersFile() async throws {
        let queue = makeQueue()
        let source = try createTestAudioFile(in: tmpDir)
        let id = queue.insertJobForTesting(mixPath: source, state: .error)

        queue.removeJob(id: id)
        await queue.lastRecordingRelocation?.value

        XCTAssertTrue(exists(source))
        XCTAssertEqual(names(in: recordingsDir), [])
    }

    // MARK: - A finished job whose move failed

    func testAFinishedJobSaysThatItsRecordingCouldNotBeMovedAndTheCleanupTriesAgain() async throws {
        let queue = makeQueue()
        let job = try makeRecordedJob()
        // A file where the folder belongs: the notes can be written, the recording cannot.
        try Data().write(to: recordingsDir)
        queue.enqueue(job)
        await queue.awaitProcessing()

        let finished = try XCTUnwrap(queue.jobs.first)
        XCTAssertEqual(finished.state, .done, "test premise")
        XCTAssertEqual(finished.warnings.filter { $0 == PipelineQueue.recordingNotMovedWarning }.count, 1, "\(finished.warnings)")
        XCTAssertEqual(names(in: stagingDir).count, 3, "nothing may be deleted")

        try FileManager.default.removeItem(at: recordingsDir)
        queue.removeJob(id: job.id)
        await queue.lastRecordingRelocation?.value

        XCTAssertEqual(names(in: stagingDir), [])
        XCTAssertEqual(names(in: recordingsDir).count, 3)
    }

    /// A run repeated after a quit, with the warning of the run before it.
    func testAMoveThatWorksTakesTheWarningBack() async throws {
        let queue = makeQueue()
        var job = try makeRecordedJob()
        job.warnings = [PipelineQueue.recordingNotMovedWarning]
        queue.enqueue(job)
        await queue.awaitProcessing()

        XCTAssertEqual(queue.jobs.first?.state, .done, "test premise")
        XCTAssertEqual(queue.jobs.first?.warnings, [])
    }

    // MARK: - Fixture

    private var stagingDir: URL {
        tmpDir.appendingPathComponent("staging")
    }

    private var recordingsDir: URL {
        tmpDir.appendingPathComponent("output/recordings")
    }

    private func names(in folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
    }

    private func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    private func stagedMix() throws -> URL {
        let mix = stagingDir.appendingPathComponent("20261030_120000\(RecordingFileSuffix.mix)")
        try FileManager.default.moveItem(at: createTestAudioFile(in: stagingDir), to: mix)
        return mix
    }

    private func makeRecordedJob() throws -> PipelineJob {
        let mix = try stagedMix()
        let app = stagingDir.appendingPathComponent("20261030_120000\(RecordingFileSuffix.app)")
        let mic = stagingDir.appendingPathComponent("20261030_120000\(RecordingFileSuffix.mic)")
        for track in [app, mic] {
            try FileManager.default.copyItem(at: mix, to: track)
        }
        return PipelineJob(meetingTitle: "Standup", appName: "Teams", mixPath: mix, appPath: app, micPath: mic, micDelay: 0)
    }

    private func makeQueue(transcribing text: String = "Hello", inFlightRuns: InFlightRunRegistry? = nil) -> PipelineQueue {
        let engine = MockEngine()
        engine.segmentsToReturn = text.isEmpty ? [] : [TimestampedSegment(start: 0, end: 5, text: text)]
        let output = tmpDir.appendingPathComponent("output")
        try? FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        return PipelineQueue(
            engine: engine, diarizationFactory: { MockDiarization() }, protocolGeneratorFactory: { MockProtocolGen() },
            outputDir: output, logDir: tmpDir, stagingDir: stagingDir,
            inFlightRuns: inFlightRuns ?? InFlightRunRegistry(),
        )
    }
}
