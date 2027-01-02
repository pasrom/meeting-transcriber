#if !APPSTORE
    import Core
    import Foundation
    import os

    /// A program that does not run on the app's responsibility. macOS decides
    /// about the microphone, Screen Recording, Accessibility and the like by the
    /// process responsible for the one that asks, and a child started by
    /// `Process` leaves that at the app: it can use whatever the user allowed the
    /// app. This one is responsible for itself.
    ///
    /// Foundation has no way to ask for that, so this calls `posix_spawn` itself,
    /// with the private `responsibility_spawnattrs_setdisclaim`. The program is
    /// started suspended and runs only once the system names it as responsible for
    /// itself. When a call is not there, fails or has no effect, it never runs.
    ///
    /// The rest is as `Process` does it: a process group of its own, no open file
    /// but the three standard ones and `settings`, no signal ignored or blocked.
    final class DisclaimedProcess: ChildProcess {
        /// The two private calls, nil where this macOS does not have them.
        struct Calls: Sendable {
            /// Marks the attributes of a start; 0 when that worked.
            var disclaim: (@Sendable (_ attributes: UnsafeMutablePointer<posix_spawnattr_t?>) -> Int32)?
            /// The process responsible for another one.
            var responsible: (@Sendable (_ pid: pid_t) -> pid_t)?

            static let system: Self = {
                typealias Disclaim = @convention(c) (UnsafeMutablePointer<posix_spawnattr_t?>, Int32) -> Int32
                typealias Responsible = @convention(c) (pid_t) -> pid_t
                let process = dlopen(nil, RTLD_NOW)
                var calls = Self()
                if let symbol = dlsym(process, "responsibility_spawnattrs_setdisclaim") {
                    let function = unsafeBitCast(symbol, to: Disclaim.self)
                    calls.disclaim = { function($0, 1) }
                }
                if let symbol = dlsym(process, "responsibility_get_pid_responsible_for_pid") {
                    let function = unsafeBitCast(symbol, to: Responsible.self)
                    calls.responsible = { function($0) }
                }
                return calls
            }()
        }

        /// The app cannot give up its responsibility for a program.
        enum DisclaimError: Error {
            case unavailable
            case failed(Int32)
            /// The call reported success, and another process is responsible.
            case withoutEffect
        }

        enum End: Equatable {
            case exited(Int32)
            case signalled(Int32)
            /// It is gone, and the system did not say how it ended.
            case unknown
        }

        private struct State {
            var pid: pid_t = 0
            var end = End.unknown
        }

        private let path: String
        private let environment: [String: String]
        private let folder: URL
        private let input: FileHandle
        private let errorOutput: FileHandle
        private let output: FileHandle?
        private let settings: (handle: FileHandle, descriptor: Int32)?
        private let calls: Calls
        private let beforeItRuns: @Sendable (pid_t) -> Void
        private let state = OSAllocatedUnfairLock(initialState: State())

        /// Where the program finds `settings`.
        static let settingsDescriptor: Int32 = 3

        /// Without an `output`, standard output is discarded. There are no arguments.
        init(
            path: String, environment: [String: String], folder: URL, input: FileHandle, errorOutput: FileHandle, output: FileHandle? = nil,
            settings: FileHandle? = nil, settingsDescriptor: Int32 = settingsDescriptor,
            calls: Calls = .system, beforeItRuns: @escaping @Sendable (pid_t) -> Void = { _ in },
        ) {
            self.path = path
            self.environment = environment
            self.folder = folder
            self.input = input
            self.errorOutput = errorOutput
            self.output = output
            self.settings = settings.map { ($0, settingsDescriptor) }
            self.calls = calls
            self.beforeItRuns = beforeItRuns
        }

        var processIdentifier: Int32 {
            state.withLock(\.pid)
        }

        /// To be read after the end only.
        var end: End {
            state.withLock(\.end)
        }

        /// -1, which no program ends with, when it is not known.
        var terminationStatus: Int32 {
            switch end {
            case let .exited(status), let .signalled(status): status
            case .unknown: -1
            }
        }

        /// Throws a `DisclaimError`, or a `POSIXError` when the system does not
        /// start the program. Both come from the start itself, so neither can be
        /// mistaken for an exit code.
        func start(whenExited: @escaping @Sendable () -> Void) throws {
            guard let disclaim = calls.disclaim, let responsible = calls.responsible else {
                throw DisclaimError.unavailable
            }
            let pid = try spawnSuspended(disclaim)
            guard responsible(pid) == pid else {
                kill(pid, SIGKILL)
                _ = Self.reap(pid)
                throw DisclaimError.withoutEffect
            }
            state.withLock { $0.pid = pid }
            beforeItRuns(pid)
            let exit = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global())
            // Holds the source until the end, and itself until the cancel.
            exit.setEventHandler { [state] in
                exit.cancel()
                let end = Self.reap(pid)
                state.withLock { $0.end = end }
                whenExited()
            }
            exit.activate()
            kill(pid, SIGCONT)
        }

        private static func reap(_ pid: pid_t) -> End {
            var status: Int32 = 0
            var reaped = waitpid(pid, &status, 0)
            while reaped == -1, errno == EINTR {
                reaped = waitpid(pid, &status, 0)
            }
            guard reaped == pid else { return .unknown }
            let signal = status & 0x7F
            return signal == 0 ? .exited((status >> 8) & 0xFF) : .signalled(signal)
        }

        private func spawnSuspended(_ disclaim: (UnsafeMutablePointer<posix_spawnattr_t?>) -> Int32) throws -> pid_t {
            var attributes: posix_spawnattr_t?
            try check(posix_spawnattr_init(&attributes))
            defer { posix_spawnattr_destroy(&attributes) }
            let flags = POSIX_SPAWN_START_SUSPENDED | POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK
            try check(posix_spawnattr_setflags(&attributes, Int16(flags)))
            try check(posix_spawnattr_setpgroup(&attributes, 0))
            var signals = sigset_t()
            sigemptyset(&signals)
            try check(posix_spawnattr_setsigmask(&attributes, &signals))
            sigfillset(&signals)
            try check(posix_spawnattr_setsigdefault(&attributes, &signals))
            let refusal = disclaim(&attributes)
            guard refusal == 0 else { throw DisclaimError.failed(refusal) }

            var actions: posix_spawn_file_actions_t?
            try check(posix_spawn_file_actions_init(&actions))
            defer { posix_spawn_file_actions_destroy(&actions) }
            try check(posix_spawn_file_actions_adddup2(&actions, input.fileDescriptor, STDIN_FILENO))
            try check(
                output.map { posix_spawn_file_actions_adddup2(&actions, $0.fileDescriptor, STDOUT_FILENO) }
                    ?? posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0),
            )
            try check(posix_spawn_file_actions_adddup2(&actions, errorOutput.fileDescriptor, STDERR_FILENO))
            if let (handle, descriptor) = settings {
                let settings = handle.fileDescriptor
                // Last, since it takes the place of what the app has there. A
                // copy onto itself would stay closed in the program.
                try check(
                    settings == descriptor
                        ? posix_spawn_file_actions_addinherit_np(&actions, settings)
                        : posix_spawn_file_actions_adddup2(&actions, settings, descriptor),
                )
            }
            try check(posix_spawn_file_actions_addchdir_np(&actions, folder.path))

            var arguments = [strdup(path), nil]
            var variables = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
            defer { (arguments + variables).forEach { free($0) } }
            var pid: pid_t = 0
            try check(posix_spawn(&pid, path, &actions, &attributes, &arguments, &variables))
            return pid
        }

        /// These calls return the error number and do not set `errno`.
        private func check(_ code: Int32) throws {
            guard code == 0 else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
        }
    }
#endif
