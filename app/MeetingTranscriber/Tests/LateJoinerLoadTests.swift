import FluidAudio
@testable import MeetingTranscriber
import os
@testable import SpeechProcessing
import WhisperKit
import XCTest

/// A job that joined the launch download needs a load of its own after it, unless
/// another caller has loaded the model by the time the job goes on. On its way back
/// from the wait a job briefly leaves the main actor, so that caller can be faster.
/// These tests force that order by holding whatever the job runs outside the main actor.
@MainActor
final class LateJoinerLoadTests: XCTestCase {
    private enum LateCaller: CaseIterable {
        case job, cancelledJob
        /// Rebuilds on purpose, so the model that is there does not stop it.
        case loadModel
    }

    func testALateWhisperKitCallerLoadsAgainOnlyThroughLoadModel() async throws {
        guard #available(macOS 15, *) else { throw XCTSkip("needs a task executor preference (macOS 15)") }
        for caller in LateCaller.allCases {
            let launched = try await launchWhisperKit(with: caller)

            await finish(launched.late, on: launched.engine, loads: launched.pipeBuilds)
        }
    }

    /// The model that is there has to be the one asked for: a change drops the other.
    func testALateWhisperKitJobLoadsTheModelPickedMeanwhile() async throws {
        guard #available(macOS 15, *) else { throw XCTSkip("needs a task executor preference (macOS 15)") }
        let launched = try await launchWhisperKit(with: .job)

        launched.engine.applyModelVariant("openai_whisper-tiny")
        launched.late.executor.release()
        _ = await launched.late.task.value

        XCTAssertEqual(launched.pipeBuilds(), 2)
        XCTAssertEqual(launched.engine.modelState, .loaded)
    }

    func testALateParakeetCallerLoadsAgainOnlyThroughLoadModel() async throws {
        guard #available(macOS 15, *) else { throw XCTSkip("needs a task executor preference (macOS 15)") }
        for caller in LateCaller.allCases {
            let engine = ParakeetEngine()
            let gate = MainActorGate()
            var loads = 0
            engine.installModelManagerForTesting {
                loads += 1
                return AsrManager(config: .default)
            }
            engine.installModelDownloadForTesting(onDisk: false) { _ in await gate.wait() }
            engine.installFileTranscriptionForTesting { _, _ in throw URLError(.cannotOpenFile) }
            let launch = Task { await engine.downloadModelIfMissing() }

            let late = await join(caller, to: launch, parkedOn: gate, on: engine)
            // The launch only downloads here, so the load is another caller's.
            await engine.loadModel()
            await finish(late, on: engine) { loads }
        }
    }

    func testALateCohereCallerLoadsAgainOnlyThroughLoadModel() async throws {
        guard #available(macOS 15, *) else { throw XCTSkip("needs a task executor preference (macOS 15)") }
        for caller in LateCaller.allCases {
            // Never created: nothing here may reach the real models folder.
            let engine = CohereEngine(modelsRoot: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
            let gate = MainActorGate()
            var loads = 0
            engine.installModelLoadForTesting { _ in loads += 1 }
            engine.installModelDownloadForTesting(onDisk: false) { _ in await gate.wait() }
            engine.installSampleLoadForTesting { _ in throw URLError(.cannotOpenFile) }
            let launch = Task { await engine.downloadModelIfMissing() }

            let late = await join(caller, to: launch, parkedOn: gate, on: engine)
            await engine.loadModel()
            await finish(late, on: engine) { loads }
        }
    }

    // MARK: - Helpers

    /// A caller that joined the launch download and is held back since its end.
    @available(macOS 15, *)
    private struct Late {
        let caller: LateCaller
        let task: Task<String, Never>
        let executor: HoldingTaskExecutor
    }

    @available(macOS 15, *)
    private struct Launched {
        let engine: WhisperKitEngine
        let late: Late
        let pipeBuilds: () -> Int
    }

    /// The real launch, which loads the model once after its download.
    @available(macOS 15, *)
    private func launchWhisperKit(with caller: LateCaller) async throws -> Launched {
        let settings = try makeIsolatedSettings()
        let engines = EngineController(settings: settings)
        // A job keeps the queue busy; without a queue here, recording stands in.
        engines.activateModelLifetime(queue: { nil }, isRecording: { true })
        let pipe = try await WhisperKit(WhisperKitConfig(verbose: false, load: false, download: false))
        let folder = URL(fileURLWithPath: "/unused-model")
        let gate = MainActorGate()
        var isOnDisk = false
        var pipeBuilds = 0
        engines.whisperKit.installModelSourceForTesting(WhisperKitModelSource(
            locateLocal: { _ in isOnDisk ? folder : nil },
            download: { _, _ in
                await gate.wait()
                isOnDisk = true
                return folder
            },
            makePipe: { _, _ in
                pipeBuilds += 1
                return pipe
            },
        ))

        let launch = Task { await engines.preloadActiveModel() }
        let late = await join(caller, to: launch, parkedOn: gate, on: engines.whisperKit)
        XCTAssertEqual(pipeBuilds, 1, "\(caller) was not late")
        XCTAssertEqual(engines.whisperKit.modelState, .loaded)
        return Launched(engine: engines.whisperKit, late: late) { pipeBuilds }
    }

    /// Lets `caller` join the download parked on `gate`, then lets `launch` end while
    /// the caller is held back.
    @available(macOS 15, *)
    private func join(
        _ caller: LateCaller, to launch: Task<Void, Never>, parkedOn gate: MainActorGate,
        on engine: any TranscribingEngine,
    ) async -> Late {
        await waitFor(gate.hasWaiter, timeout: regressionCeiling)
        var hasStarted = false
        let body: @MainActor () async -> String = {
            hasStarted = true
            return await outcome {
                if caller == .loadModel {
                    await engine.loadModel()
                } else {
                    _ = try await engine.transcribeSegments(audioPath: URL(fileURLWithPath: "/missing.wav"))
                }
            }
        }
        let executor = HoldingTaskExecutor()
        let task = Task(executorPreference: executor) { await body() }
        await waitFor(hasStarted, timeout: regressionCeiling)
        // Up to the join the caller stays on the main actor, but with an executor
        // preference each call queues there again. Each empty job runs after
        // everything already queued, so twenty of them outlast the calls. Should they
        // not, the cancelled job turns red: held before the join, it would find the
        // model loaded and go on to its decode instead of ending as cancelled.
        for _ in 0 ..< 20 {
            await Task { @MainActor in }.value
        }
        executor.hold()
        gate.open()
        await launch.value
        await waitFor(executor.isHolding, timeout: regressionCeiling)
        return Late(caller: caller, task: task, executor: executor)
    }

    /// The model is loaded by now: lets the late caller go on and checks what it does.
    @available(macOS 15, *)
    private func finish(_ late: Late, on engine: any TranscribingEngine, loads: () -> Int) async {
        XCTAssertEqual(loads(), 1, "\(late.caller) was not late")

        if late.caller == .cancelledJob { late.task.cancel() }
        late.executor.release()
        let ending = await late.task.value

        XCTAssertEqual(ending == "cancelled", late.caller == .cancelledJob, "\(late.caller) \(ending)")
        XCTAssertEqual(loads(), late.caller == .loadModel ? 2 : 1, "loads after \(late.caller)")
        XCTAssertEqual(engine.modelState, .loaded)
    }
}

/// Holds back what a task runs outside of any actor, from `hold()` until `release()`.
@available(macOS 15, *)
private final class HoldingTaskExecutor: TaskExecutor {
    private struct State {
        var holdsBack = false
        var jobs: [UnownedJob] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var isHolding: Bool {
        state.withLock { !$0.jobs.isEmpty }
    }

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        let isHeld = state.withLock { current in
            if current.holdsBack { current.jobs.append(job) }
            return current.holdsBack
        }
        if !isHeld { run(job) }
    }

    func hold() {
        state.withLock { $0.holdsBack = true }
    }

    func release() {
        let jobs = state.withLock { current in
            defer { current = State() }
            return current.jobs
        }
        for job in jobs {
            run(job)
        }
    }

    private func run(_ job: UnownedJob) {
        let executor = asUnownedTaskExecutor()
        DispatchQueue.global().async { job.runSynchronously(on: executor) }
    }
}
