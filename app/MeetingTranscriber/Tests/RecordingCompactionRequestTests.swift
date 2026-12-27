@testable import MeetingTranscriber
@testable import Pipeline
import XCTest

/// How requests for the two kinds of compaction work combine when callers
/// join a run that is going on.
@MainActor
final class RecordingCompactionRequestTests: XCTestCase {
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var fixture: RetentionQueueFixture!

    override func setUp() async throws {
        try await super.setUp()
        fixture = try RetentionQueueFixture(tmpDir: makeTempDirectory(prefix: "compaction_requests"))
        fixture.enabled = false
    }

    override func tearDown() async throws {
        fixture = nil
        try await super.tearDown()
    }

    /// Joining two queued request lists keeps every kind, each once, the
    /// mix drop before FLAC.
    func testJoinedRequestsKeepEveryKindWithTheMixDropFirst() {
        let flac = RecordingCompactionPlan.Request.awaiting(.flac)
        let mix = RecordingCompactionPlan.Request.awaiting(.mixDrop)
        XCTAssertEqual(RecordingCompactionPlan.joined([flac], [mix]), [mix, flac])
        XCTAssertEqual(RecordingCompactionPlan.joined(RecordingCompactionPlan.automaticRequests, [flac]), [mix, flac])
        XCTAssertEqual(RecordingCompactionPlan.joined([], [flac]), [flac])
    }

    /// Two callers that join a run going on with different requests both
    /// get their work: a later request for FLAC alone does not drop a queued
    /// mix drop.
    func testARunJoinedByALaterRequestStillDropsTheMix() async throws {
        let hold = FirstSweepHold()
        let compaction = fixture.makeCompaction(steps: hold.steps, isEnabled: { false }, dropsMix: { true })
        let (_, files) = try fixture.seedMixedRecording()
        let first = Task { await compaction.run(fixture.compactionContext(), requests: [.awaiting(.flac)]) }
        await waitFor(hold.sweeps == 1, timeout: .seconds(10))
        let second = Task { await compaction.run(fixture.compactionContext(), requests: [.awaiting(.mixDrop)]) }
        for _ in 0 ..< 5 {
            await Task.yield()
        }
        let third = Task { await compaction.run(fixture.compactionContext(), requests: [.awaiting(.flac)]) }
        for _ in 0 ..< 5 {
            await Task.yield()
        }
        hold.release()
        _ = await (first.value, second.value, third.value)

        XCTAssertFalse(CompactionDisk.exists(files.mix), "the queued mix drop was dropped by a later request")
        XCTAssertEqual(hold.sweeps, 2, "the joiners share one run after the first")
    }

    /// One job can save where the queue does not, and the next job's request
    /// is for the queue's folder again.
    func testARequestForAnotherFolderDoesNotTakeAQueuedOnesPlace() async throws {
        let hold = FirstSweepHold()
        let compaction = fixture.makeCompaction(steps: hold.steps, isEnabled: { false }, dropsMix: { true })
        let first = Task { await compaction.run(self.context(for: "elsewhere")) }
        await waitFor(hold.sweeps == 1, timeout: .seconds(10))
        let (_, files) = try fixture.seedMixedRecording()
        let second = Task { await compaction.run(fixture.compactionContext()) }
        for _ in 0 ..< 5 {
            await Task.yield()
        }
        let third = Task { await compaction.run(self.context(for: "elsewhere")) }
        for _ in 0 ..< 5 {
            await Task.yield()
        }
        hold.release()
        _ = await (first.value, second.value, third.value)

        XCTAssertFalse(CompactionDisk.exists(files.mix), "the run for its folder was displaced")
        XCTAssertEqual(hold.sweeps, 3)
    }

    private func context(for folder: String) -> RecordingCompaction.Context {
        .init(
            excludedPaths: { [] }, repointJobAudio: { _, _, _ in },
            outputRoot: fixture.tmpDir.appendingPathComponent(folder, isDirectory: true), scopeRoot: nil, securityScope: .live,
        )
    }
}
