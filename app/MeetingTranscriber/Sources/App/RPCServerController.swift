#if !APPSTORE
    import Automation
    import Foundation
    import Observation

    // MARK: - RPCServing

    /// The slice of `DebugRPCServer` the controller drives. A protocol so the
    /// lifecycle (start/stop/token-rotation reconciliation) is testable against a
    /// spy without binding a real socket. `@MainActor` to match `DebugRPCServer`'s
    /// isolation (and the controller's) — the whole lifecycle runs on the main actor.
    @MainActor
    protocol RPCServing: AnyObject {
        var onEvent: ((RPCServerEvent) -> Void)? { get set }
        func start()
        func stop()
    }

    extension DebugRPCServer: RPCServing {}

    /// How the server is doing, for Settings.
    enum RPCServerStatus: Equatable {
        case off
        /// Asked to listen, no answer yet.
        case starting
        case running
        /// Down, with another start to come.
        case retrying(RPCServerFailure)
        /// Down until the user switches it off and on.
        case gaveUp(RPCServerFailure)

        /// What Settings says below a switch that is on without a server behind
        /// it; nil while there is nothing to say.
        var problem: String? {
            switch self {
            case .off, .starting, .running:
                nil

            case let .retrying(failure):
                "\(Self.text(failure)) Trying again."

            case let .gaveUp(failure):
                "\(Self.text(failure)) To try again, turn this off and on."
            }
        }

        private static func text(_ failure: RPCServerFailure) -> String {
            switch failure {
            case .portInUse: "Not running: port \(DebugRPCServer.defaultPort) is in use by another program."
            case .other: "Not running: the server could not start."
            }
        }
    }

    // MARK: - RPCServerController

    /// Owns the debug RPC server's lifecycle: the launch-time enable gate, the
    /// settings-driven start/stop, and a fresh bearer token for every start.
    ///
    /// Extracted from `AppState` as a concern-specific controller (see the AppState
    /// god-class split). `AppState` keeps the state projection (`rpcStateSnapshot`)
    /// and the speaker-DB actions (both used by tests + reading the whole AppState);
    /// it supplies a fully-wired server via the `makeServer` closure passed to
    /// `activate()` (a post-init context, so the closure can capture AppState).
    ///
    /// Whole file is `#if !APPSTORE` — the sandboxed App Store build has no RPC server.
    @Observable
    @MainActor
    final class RPCServerController {
        /// How long after each failure in a row the next start comes; after the
        /// last one it gives up. Enough for a port that an app which has just
        /// ended still holds, not a loop against a program that keeps it.
        static let retryDelays: [Duration] = [.seconds(2), .seconds(5), .seconds(15), .seconds(30)]
        /// A server that has listened this long starts the count anew when it fails.
        static let stableAfter: Duration = .seconds(60)

        private(set) var status: RPCServerStatus = .off
        @ObservationIgnored private(set) var server: (any RPCServing)?

        @ObservationIgnored private var failuresInARow = 0
        @ObservationIgnored private var listeningSince: ContinuousClock.Instant?
        @ObservationIgnored private var retry: Task<Void, Never>?

        private let isEnabled: () -> Bool
        private let envForceEnabled: () -> Bool
        private let makeToken: () -> String
        private let now: () -> ContinuousClock.Instant
        private let sleep: (Duration) async throws -> Void
        @ObservationIgnored private var makeServer: ((String) -> (any RPCServing)?)?

        init(
            isEnabled: @escaping () -> Bool,
            envForceEnabled: @escaping () -> Bool = { DebugRPCServer.enabled },
            makeToken: @escaping () -> String = { DebugRPCServer.makeToken() },
            now: @escaping () -> ContinuousClock.Instant = { .now },
            sleep: @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        ) {
            self.isEnabled = isEnabled
            self.envForceEnabled = envForceEnabled
            self.makeToken = makeToken
            self.now = now
            self.sleep = sleep
        }

        /// Wire the server factory, run the launch-time enable gate, and arm the
        /// settings observer. Called once from `AppState.init`.
        ///
        /// Launch gate: the env var force-enables OR the persisted setting is on.
        /// After init, the setting is the sole driver via `apply()`, so toggling
        /// off mid-session works even when the env var was set at launch.
        /// `makeServer` receives the bearer token the server must accept.
        func activate(makeServer: @escaping (String) -> (any RPCServing)?) {
            self.makeServer = makeServer
            if envForceEnabled() || isEnabled() {
                start()
            }
            observe()
        }

        /// Reconcile the server with the current setting (the toggle path). A
        /// toggle off → on starts a new server, and with it a new token (see
        /// `start()`).
        func apply() {
            guard isEnabled() else {
                stop()
                return
            }
            // A start that is due after a failure stays due.
            if retry == nil { start() }
        }

        private func stop() {
            retry?.cancel()
            retry = nil
            failuresInARow = 0
            server?.stop()
            server = nil
            status = .off
        }

        private func start() {
            // Single-flight: never build/start a second server while one is live.
            // Two start signals race at launch — the gate in `activate()` and the
            // observer's `onChange` — and the field hit a third, cross-instance
            // path (SwiftUI re-evaluating the `@State` default that constructs
            // `AppState`). Without this guard a second `makeServer()` overwrites
            // `self.server`, dropping the last strong ref to the live instance #1
            // while instance #2 fails to bind the already-held port. The toggle-off
            // path that stops + nils `server` re-opens this gate as intended.
            guard server == nil, let makeServer else { return }
            // A fresh token for every start, the launch included. A token that
            // outlived the previous run may already be known to another local
            // process: clients send it to whoever listens on the port, and while
            // the app is not running that can be anyone, who could then replay it
            // once the app is back. The server takes the token from here rather
            // than re-reading the file, so the two cannot disagree. `mt-cli` and
            // the scripts read the file for each run, so a restart costs them
            // nothing.
            let token = makeToken()
            guard let server = makeServer(token) else { return }
            // Held before the start, which can fail on the spot. Weak: the
            // server holds the closure.
            self.server = server
            // Between two tries the reason stays shown, rather than blinking.
            if failuresInARow == 0 { status = .starting }
            server.onEvent = { [weak self, weak server] event in
                guard let self, let server, self.server === server else { return }
                handle(event)
            }
            server.start()
        }

        private func handle(_ event: RPCServerEvent) {
            switch event {
            case .listening:
                listeningSince = now()
                status = .running

            case let .failed(failure):
                // A dead server kept here would block every later start.
                server = nil
                if let listeningSince, now() - listeningSince >= Self.stableAfter { failuresInARow = 0 }
                listeningSince = nil
                guard failuresInARow < Self.retryDelays.count else {
                    status = .gaveUp(failure)
                    return
                }
                let delay = Self.retryDelays[failuresInARow]
                failuresInARow += 1
                status = .retrying(failure)
                retry = Task { [weak self, sleep] in
                    guard await (try? sleep(delay)) != nil, !Task.isCancelled, let self else { return }
                    retry = nil
                    start()
                }
            }
        }

        /// `withObservationTracking` is one-shot — re-arm after each fire so the
        /// controller reacts to every toggle of the enable setting, not just the first.
        private func observe() {
            withObservationTracking {
                _ = isEnabled()
            } onChange: { [weak self] in
                Task { @MainActor in
                    guard let self else { return }
                    self.apply()
                    self.observe()
                }
            }
        }
    }
#endif
