@testable import Audio
@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline
@testable import SpeechProcessing
import XCTest

/// Stage 3 moves a job's audio without holding the main actor, and a job
/// removed while its files are on the way ends with its recording in the
/// output folder and nothing else.
@MainActor
// swiftlint:disable:next attributes balanced_xctest_lifecycle
final class StageThreeMoveOffMainActorTests: XCTestCase {
    // swiftlint:disable implicitly_unwrapped_optional
    private var tmpDir: URL!
    private var registry: RecordingRetentionRegistry!
    // swiftlint:enable implicitly_unwrapped_optional

    override func setUp() async throws {
        try await super.setUp()
        tmpDir = try makeTempDirectory(prefix: "stage3_move")
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        registry = RecordingRetentionRegistry(path: tmpDir.appendingPathComponent(RecordingRetentionRegistry.filename))
    }

    /// Both parked moves are held while the main actor goes on: on the main
    /// actor, the first one would stop this test at its first wait.
    func testTheMainActorGoesOnWhileTheRecordingAndTheSidecarsAreMoved() async throws {
        let mover = HeldMover(holdsSuffixes: [RecordingFileSuffix.mix, SpeakerNamingStore.mixSuffix])
        let queue = makeQueue(mover: mover)
        let job = try makeRecordedJob()
        queue.enqueue(job)

        for suffix in [RecordingFileSuffix.mix, SpeakerNamingStore.mixSuffix] {
            await waitFor(mover.isHolding(suffix), timeout: .seconds(10))
            XCTAssertTrue(mover.isHolding(suffix), "\(suffix) was not held")
            mover.release(suffix)
        }
        await queue.awaitProcessing()

        XCTAssertEqual(queue.jobs.first?.state, .done)
        XCTAssertFalse(mover.sawMainThread)
        XCTAssertEqual(
            names(in: recordingsDir).filter { $0.hasSuffix(".wav") },
            [RecordingFileSuffix.mix, SpeakerNamingStore.mixSuffix].map { job.artifactStem + $0 }.sorted(),
        )
    }

    func testACancelWhileTheRecordingIsMovedStartsNoSecondMoveAndWritesNoNotes() async throws {
        let mover = HeldMover(holdsSuffixes: [RecordingFileSuffix.mix])
        let queue = makeQueue(mover: mover)
        let job = try makeRecordedJob()
        queue.enqueue(job)
        await waitFor(mover.isHolding(RecordingFileSuffix.mix), timeout: .seconds(10))

        queue.cancelJob(id: job.id)
        XCTAssertNil(queue.lastRecordingRelocation, "a second move of the same files was started")
        XCTAssertEqual(StagingLeftoverList(logDir: tmpDir).load().count, 1, "a quit during the copy would lose sight of it")
        mover.release(RecordingFileSuffix.mix)
        await waitFor(!queue.isProcessing, timeout: .seconds(10))

        XCTAssertEqual(mover.moves, [job.artifactStem + RecordingFileSuffix.mix])
        XCTAssertEqual(names(in: stagingDir), [])
        XCTAssertEqual(names(in: recordingsDir), [job.artifactStem + RecordingFileSuffix.mix])
        XCTAssertEqual(names(in: protocolsDir), [job.artifactStem + ".txt"], "saved before the cancel, and no notes after it")
        XCTAssertEqual(StagingLeftoverList(logDir: tmpDir).load(), [])
        XCTAssertEqual(registry.entries, [], "a cancelled meeting's recording is never due")
    }

    func testSidecarsThatArriveAfterACancelAreRemovedAgain() async throws {
        let mover = HeldMover(holdsSuffixes: [SpeakerNamingStore.mixSuffix])
        let queue = makeQueue(mover: mover)
        let job = try makeRecordedJob()
        queue.enqueue(job)
        await waitFor(mover.isHolding(SpeakerNamingStore.mixSuffix), timeout: .seconds(10))

        queue.cancelJob(id: job.id)
        mover.release(SpeakerNamingStore.mixSuffix)
        await waitFor(!queue.isProcessing, timeout: .seconds(10))

        XCTAssertEqual(names(in: recordingsDir), [job.artifactStem + RecordingFileSuffix.mix], "only the recording is kept")
    }

    // MARK: - Fixture

    private var stagingDir: URL {
        tmpDir.appendingPathComponent("staging")
    }

    private var recordingsDir: URL {
        tmpDir.appendingPathComponent("output/recordings")
    }

    private var protocolsDir: URL {
        tmpDir.appendingPathComponent("output/protocols")
    }

    private func names(in folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
    }

    private func makeRecordedJob() throws -> PipelineJob {
        let mix = stagingDir.appendingPathComponent("20261030_120000\(RecordingFileSuffix.mix)")
        try FileManager.default.moveItem(at: createTestAudioFile(in: tmpDir), to: mix)
        return PipelineJob(meetingTitle: "Standup", appName: "Teams", mixPath: mix, appPath: nil, micPath: nil, micDelay: 0)
    }

    private func makeQueue(mover: HeldMover) -> PipelineQueue {
        let engine = MockEngine()
        engine.segmentsToReturn = [TimestampedSegment(start: 0, end: 5, text: "Hello")]
        let move: PipelineQueue.MoveRecordingFile = { try mover.move($0, to: $1) }
        return PipelineQueue(
            engine: engine, diarizationFactory: { MockDiarization() }, protocolGeneratorFactory: { MockProtocolGen() },
            outputDir: tmpDir.appendingPathComponent("output"), logDir: tmpDir, stagingDir: stagingDir,
            inFlightRuns: InFlightRunRegistry(),
            recordingRetention: RecordingRetention(registry: registry) { RecordingRetentionSettings(enabled: false, days: 0) },
            moveRecordingFile: move,
        )
    }
}

/// Moves files as production does, and holds the calls for the given suffixes
/// until they are released, as a copy to a slow volume would. A call on the
/// main thread is recorded and not held, so a regression fails the test
/// instead of stopping it.
private final class HeldMover: @unchecked Sendable {
    private let condition = NSCondition()
    private var toHold: Set<String>
    private var holding: Set<String> = []
    private var names: [String] = []
    private var onMain = false

    init(holdsSuffixes: Set<String>) {
        toHold = holdsSuffixes
    }

    var moves: [String] {
        condition.withLock { names }
    }

    var sawMainThread: Bool {
        condition.withLock { onMain }
    }

    func isHolding(_ suffix: String) -> Bool {
        condition.withLock { holding.contains(suffix) }
    }

    func release(_ suffix: String) {
        condition.withLock {
            toHold.remove(suffix)
            condition.broadcast()
        }
    }

    func move(_ source: URL, to destination: URL) throws {
        condition.withLock {
            names.append(destination.lastPathComponent)
            guard !Thread.isMainThread else {
                onMain = true
                return
            }
            guard let suffix = toHold.first(where: { destination.lastPathComponent.hasSuffix($0) }) else { return }
            holding.insert(suffix)
            // The deadline only keeps a failing test from hanging the suite.
            let deadline = Date().addingTimeInterval(30)
            while toHold.contains(suffix), condition.wait(until: deadline) {}
            holding.remove(suffix)
        }
        try PipelineQueue.liveMoveRecordingFile(source, destination)
    }
}
