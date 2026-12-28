#if !APPSTORE
    @testable import Automation
    import os
    import XCTest

    /// A volume that stopped answering, stood in for by a copy that waits until
    /// the test lets it go: nothing ends such a read from outside.
    final class HookCopyLimitTests: XCTestCase {
        private struct Rig {
            let folder: URL
            let hook: String
            let ran: URL
            let copies: [HookFileCopy]
            let clock = ManualClock()
            let arrived = DispatchSemaphore(value: 0)
            let volumeAnswers = DispatchSemaphore(value: 0)
            let copyReturned = DispatchSemaphore(value: 0)

            /// Runs the hook as production does, but for the read that hangs
            /// first.
            func start() -> Task<HookRun, Never> {
                let hangs: HookCopying.Copy = { [arrived, volumeAnswers, copyReturned] workspace, copies, isAbandoned in
                    defer { copyReturned.signal() }
                    arrived.signal()
                    volumeAnswers.wait()
                    // The write that was under way when the read hung.
                    let input = workspace.folder.appendingPathComponent("input", isDirectory: true)
                    try FileManager.default.createDirectory(at: input, withIntermediateDirectories: true)
                    try workspace.add(copies, isAbandoned: isAbandoned)
                }
                let runner = HookRunner(timeout: 600, temporaryFolder: folder, clock: clock, copy: hangs)
                return Task { [hook, copies] in await runner.run(hook, input: Data(), copies: copies) }
            }

            var folders: [String] {
                (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
            }
        }

        private func makeRig() throws -> Rig {
            let dir = try makeTempDirectory(prefix: "hook_copy_limit").withoutLinks
            let folder = dir.appendingPathComponent("tmp", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let source = dir.appendingPathComponent("notes.md")
            try Data("# Notes".utf8).write(to: source)
            let ran = dir.appendingPathComponent("ran")
            return try Rig(
                folder: folder, hook: makeExecutableScript(in: dir, name: "hook", body: "touch '\(ran.path)'"), ran: ran,
                copies: [HookFileCopy(path: "input/notes.md", source: source, label: "notes file")],
            )
        }

        private func wait(for semaphore: DispatchSemaphore) async -> Bool {
            await withCheckedContinuation { continuation in
                DispatchQueue.global().async { continuation.resume(returning: semaphore.wait(timeout: .now() + 30) == .success) }
            }
        }

        /// The late copy finds that nobody waits, and leaves nothing behind.
        private func assertALateAnswerLeavesNothing(_ rig: Rig, line: UInt = #line) async {
            rig.volumeAnswers.signal()
            let returned = await wait(for: rig.copyReturned)
            XCTAssertTrue(returned, line: line)
            for _ in 0 ..< 200 where !rig.folders.isEmpty {
                try? await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(rig.folders, [], line: line)
            XCTAssertFalse(FileManager.default.fileExists(atPath: rig.ran.path), line: line)
        }

        func testACopyThatHangsEndsTheRunAtTheLimit() async throws {
            let rig = try makeRig()
            let run = rig.start()
            let arrived = await wait(for: rig.arrived)
            XCTAssertTrue(arrived)
            await rig.clock.advance(by: .seconds(600))

            let outcome = await outcome(of: run)
            XCTAssertEqual(outcome, .copyingTimedOut)
            XCTAssertEqual(outcome?.summary, "not started: its files could not be copied within 10 minutes")
            await assertALateAnswerLeavesNothing(rig)
        }

        func testACopyThatHangsDoesNotKeepARunFromBeingStopped() async throws {
            let rig = try makeRig()
            let run = rig.start()
            let arrived = await wait(for: rig.arrived)
            XCTAssertTrue(arrived)
            run.cancel()

            let outcome = await outcome(of: run)
            XCTAssertEqual(outcome, .stopped)
            await assertALateAnswerLeavesNothing(rig)
        }

        /// If its files were copied all the same, a missing one could become the
        /// outcome of a run the user withdrew.
        func testARunStoppedBeforehandCopiesNothing() async throws {
            let rig = try makeRig()
            let copied = expectation(description: "a copy was started")
            copied.isInverted = true
            let runner = HookRunner(temporaryFolder: rig.folder, copy: { _, _, _ in copied.fulfill() }) // swiftlint:disable:this trailing_closure
            let run = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return await runner.run(rig.hook, input: Data(), copies: rig.copies)
            }

            let outcome = await outcome(of: run)
            XCTAssertEqual(outcome, .stopped)
            XCTAssertEqual(rig.folders, [])
            await fulfillment(of: [copied], timeout: 0.5)
            XCTAssertFalse(FileManager.default.fileExists(atPath: rig.ran.path))
        }

        func testASlowCopyWithinTheLimitStartsTheHook() async throws {
            let rig = try makeRig()
            let run = rig.start()
            let arrived = await wait(for: rig.arrived)
            XCTAssertTrue(arrived)
            rig.volumeAnswers.signal()

            let outcome = await outcome(of: run)
            XCTAssertEqual(outcome, .succeeded)
            XCTAssertTrue(FileManager.default.fileExists(atPath: rig.ran.path))
        }

        /// Nil when it did not end, so that a missing limit fails the test
        /// instead of holding it.
        private func outcome(of run: Task<HookRun, Never>) async -> HookRun.Outcome? {
            let ended = OSAllocatedUnfairLock<HookRun.Outcome?>(initialState: nil)
            Task { let outcome = await run.value.outcome; ended.withLock { $0 = outcome } }
            for _ in 0 ..< 1000 {
                if let outcome = ended.withLock({ $0 }) { return outcome }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return nil
        }
    }
#endif
