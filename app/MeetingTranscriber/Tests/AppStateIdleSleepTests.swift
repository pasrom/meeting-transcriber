@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline
import XCTest

/// What the app holds the Mac awake for, through `AppState`'s own wiring.
@MainActor
final class AppStateIdleSleepTests: XCTestCase {
    private func makeState() throws -> (AppState, PipelineQueue) {
        let queue = try makeIsolatedQueue()
        let state = try makeIsolatedAppState(initialQueue: queue)
        addTeardownBlock { @MainActor in state.idleSleepGuard.stop() }
        return (state, queue)
    }

    private func makeJob() -> PipelineJob {
        PipelineJob(
            meetingTitle: "Sprint", appName: "Zoom", mixPath: URL(fileURLWithPath: "/missing/mix.wav"),
            appPath: nil, micPath: nil, micDelay: 0,
        )
    }

    /// Lets a change that is on its way arrive first, or a wrong hold would be missed.
    private func expect(_ holding: Bool, _ state: AppState, _ message: String, line: UInt = #line) async {
        for _ in 0 ..< 20 {
            await Task.yield()
        }
        await waitFor(state.idleSleepGuard.isHolding == holding, timeout: regressionCeiling)
        XCTAssertEqual(state.idleSleepGuard.isHolding, holding, message, line: line)
    }

    /// This queue has no engine, so the test alone moves the job.
    func testTheMacStaysAwakeOnlyWhileAJobIsWorkedOn() async throws {
        let (state, queue) = try makeState()
        let job = makeJob()
        queue.jobs = [job]
        await expect(false, state, "a queue that runs nothing")
        for (jobState, holding) in [
            (JobState.transcribing, true), (.diarizing, true), (.speakerNamingPending, false),
            (.generatingProtocol, true), (.error, false), (.transcribing, true), (.done, false),
        ] {
            queue.updateJobState(id: job.id, to: jobState)
            await expect(holding, state, jobState.rawValue)
        }
    }

    func testAWaitingJobCountsOnceTheQueueRuns() async throws {
        let (state, queue) = try makeState()
        queue.jobs = [makeJob()]
        XCTAssertFalse(queue.isWorkingOnAJob)
        queue.isProcessing = true
        await expect(true, state, "next in line")
        XCTAssertEqual(state.macAwakeNeed, .whileProgressing)
        queue.isProcessing = false
        await expect(false, state, "the queue stopped")
    }

    /// Asleep, the Mac would neither find the folder nor start the job.
    func testAJobHeldUntilItsOutputFolderIsFoundCounts() async throws {
        let (state, queue) = try makeState()
        let (held, release) = AsyncStream.makeStream(of: Void.self)
        defer { release.finish() }
        queue.beforeNextJob = { Task { for await _ in held {} } }
        queue.jobs = [makeJob()]
        await expect(false, state, "a queue that runs nothing")

        queue.triggerProcessing()

        XCTAssertTrue(queue.isHoldingJobs, "test premise")
        XCTAssertFalse(queue.isProcessing, "test premise")
        await expect(true, state, "held before its start")
        XCTAssertEqual(state.macAwakeNeed, .whileProgressing)
        queue.jobs = []
        await expect(false, state, "removed while held")
    }

    /// `isProcessing` stays set until the model call of a cancelled job returns.
    func testCancellingTheOnlyJobLetsTheMacSleep() async throws {
        let (state, queue) = try makeState()
        let job = makeJob()
        queue.jobs = [job]
        queue.isProcessing = true
        queue.updateJobState(id: job.id, to: .transcribing)
        await expect(true, state, "transcribing")

        queue.cancelJob(id: job.id)

        XCTAssertTrue(queue.isProcessing, "precondition: the cancelled run has not returned")
        await expect(false, state, "cancelled")
    }

    func testANotionExportCountsUntilItEnds() async throws {
        let (state, queue) = try makeState()
        var job = makeJob()
        job.state = .done
        job.beginNotionExport(speakerNames: [])
        queue.jobs = [job]
        await expect(true, state, "exporting")
        queue.jobs[0].finishNotionExport(succeeded: false)
        await expect(false, state, "failed, waiting for a retry")
    }

    func testTheMacStaysAwakeThroughARecordingAndNotWhileWatching() async throws {
        let (state, queue) = try makeState()
        let (loop, _) = makeTestWatchLoop(pipelineQueue: queue)
        state.watching.watchLoop = loop
        loop.start()
        await expect(false, state, "watching")
        loop.stop()

        try await loop.startMicrophoneRecording()
        await expect(true, state, "recording")
        // Hours can pass before anything changes here.
        XCTAssertEqual(state.macAwakeNeed, .always)
        queue.jobs = []
        await loop.stopManualRecording()
        queue.jobs = []
        await expect(false, state, "stopped")
    }

    /// Stop Watching in a call lets go of the loop while it still mixes.
    func testTheMacStaysAwakeWhileAStoppedRecordingIsMixed() async throws {
        let (state, _) = try makeState()
        let mix = MainActorGate()
        let work = state.watching.unfinishedRecordingWork.track { await mix.wait() }
        await expect(true, state, "mixing")
        mix.open()
        await work.value
        await expect(false, state, "mixed")
    }

    func testAQuitLetsGo() async throws {
        let (state, queue) = try makeState()
        let job = makeJob()
        queue.jobs = [job]
        queue.updateJobState(id: job.id, to: .transcribing)
        await expect(true, state, "transcribing")

        state.tearDownBeforeExit()

        XCTAssertFalse(state.idleSleepGuard.isHolding)
    }
}
