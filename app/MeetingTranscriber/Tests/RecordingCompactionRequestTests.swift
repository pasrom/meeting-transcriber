@testable import MeetingTranscriber
import os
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
        // The sweep step is synchronous, so the first run is held there on
        // its worker thread rather than at an async gate.
        let held = DispatchSemaphore(value: 0)
        let sweeps = OSAllocatedUnfairLock(initialState: 0)
        let steps = RecordingCompactionWorker.Steps.live.with(\.sweep) { folder, cutoff, keeping in
            if sweeps.withLock({ $0 += 1; return $0 }) == 1 { held.wait() }
            return RecordingCompaction.liveSweep(folder: folder, olderThan: cutoff, keeping: keeping)
        }
        let compaction = fixture.makeCompaction(steps: steps, isEnabled: { false }, dropsMix: { true })
        let (_, files) = try fixture.seedMixedRecording()
        let first = Task { await compaction.run(fixture.compactionContext(), requests: [.awaiting(.flac)]) }
        await waitFor(sweeps.withLock { $0 } == 1, timeout: .seconds(10))
        let second = Task { await compaction.run(fixture.compactionContext(), requests: [.awaiting(.mixDrop)]) }
        for _ in 0 ..< 5 {
            await Task.yield()
        }
        let third = Task { await compaction.run(fixture.compactionContext(), requests: [.awaiting(.flac)]) }
        for _ in 0 ..< 5 {
            await Task.yield()
        }
        held.signal()
        _ = await (first.value, second.value, third.value)

        XCTAssertFalse(CompactionDisk.exists(files.mix), "the queued mix drop was dropped by a later request")
        XCTAssertEqual(sweeps.withLock { $0 }, 2, "the joiners share one run after the first")
    }
}
