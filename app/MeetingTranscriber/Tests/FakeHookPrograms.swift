#if !APPSTORE
    @testable import Automation
    import Core
    import XCTest

    /// Stands in for the runner: notes every start and holds the program until
    /// the test ends it, or the dispatcher stops it.
    @MainActor
    final class FakeHookPrograms {
        private struct Program {
            let id: UUID
            let path: String
            let end: CheckedContinuation<HookRun, Never>
        }

        private(set) var started: [(path: String, input: Data)] = []
        private(set) var startedPrograms: [HookProgram] = []
        private var programs: [Program] = []
        /// Asked to start, but as if the system still worked on it.
        var holdsStarts = false
        private var heldStarts: [@Sendable () -> Void] = []

        func letStartsThrough() {
            heldStarts.forEach { $0() }
            heldStarts = []
        }

        var running: Int {
            programs.count
        }

        var run: HookDispatcher.Run {
            { program, input, _, onStart in
                await self.note(program)
                let path = switch program {
                case let .file(path): path
                case let .builtIn(hook): hook.settings.kind.rawValue
                }
                return await self.start(path, input, onStart)
            }
        }

        private func note(_ program: HookProgram) {
            startedPrograms.append(program)
        }

        private func start(_ path: String, _ input: Data, _ onStart: @escaping @Sendable () -> Void) async -> HookRun {
            let id = UUID()
            started.append((path, input))
            if holdsStarts { heldStarts.append(onStart) } else { onStart() }
            return await withTaskCancellationHandler {
                await withCheckedContinuation { programs.append(Program(id: id, path: path, end: $0)) }
            } onCancel: {
                Task { @MainActor in self.end(.stopped) { $0.id == id } }
            }
        }

        func endNext(_ outcome: HookRun.Outcome, errorOutput: String = "", path: String? = nil) {
            end(outcome, errorOutput: errorOutput) { path == nil || $0.path == path }
        }

        private func end(_ outcome: HookRun.Outcome, errorOutput: String = "", where matches: (Program) -> Bool) {
            guard let index = programs.firstIndex(where: matches) else { return }
            programs.remove(at: index).end.resume(returning: HookRun(outcome: outcome, errorOutput: errorOutput))
        }

        /// Until so many have started in all.
        func waitForStarts(_ count: Int, file: StaticString = #filePath, line: UInt = #line) async {
            let deadline = ContinuousClock.now + regressionCeiling
            while started.count < count, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(2))
            }
            XCTAssertGreaterThanOrEqual(started.count, count, "not started", file: file, line: line)
        }
    }
#endif
