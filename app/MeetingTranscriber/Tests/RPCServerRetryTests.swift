#if !APPSTORE
    @testable import Automation
    @testable import Core
    @testable import MeetingTranscriber
    import Network
    import ViewInspector
    import XCTest

    /// A server that dies by itself: started again a few times, then left alone,
    /// and named in Settings all along.
    @MainActor
    final class RPCServerRetryTests: XCTestCase {
        private final class FakeServer: RPCServing {
            var onEvent: ((RPCServerEvent) -> Void)?
            var isStopped = false
            let failsAtOnce: RPCServerFailure?

            init(failsAtOnce: RPCServerFailure? = nil) {
                self.failsAtOnce = failsAtOnce
            }

            func start() {
                if let failsAtOnce { onEvent?(.failed(failsAtOnce)) }
            }

            func stop() {
                isStopped = true
            }
        }

        private var isEnabled = true
        private var servers: [FakeServer] = []
        private var delays: [Duration] = []
        private var clock = ContinuousClock.now
        /// Holds the retries until a test lets one go.
        private var gate = MainActorGate()

        private func makeController(failsAtOnce: RPCServerFailure? = nil, waits: Bool = false) -> RPCServerController {
            let controller = RPCServerController(
                isEnabled: { [weak self] in self?.isEnabled ?? false },
                envForceEnabled: { false },
                makeToken: { "token" },
                now: { [weak self] in self?.clock ?? .now },
                sleep: { [weak self] delay in
                    self?.delays.append(delay)
                    if waits { await self?.gate.wait() }
                },
            )
            controller.activate { [weak self] _ in
                let server = FakeServer(failsAtOnce: failsAtOnce)
                self?.servers.append(server)
                return server
            }
            return controller
        }

        func testAServerThatListensIsRunning() {
            let controller = makeController()
            XCTAssertEqual(controller.status, .starting)
            servers[0].onEvent?(.listening)
            XCTAssertEqual(controller.status, .running)
            XCTAssertNil(controller.status.problem)
        }

        func testAFailedServerIsReplacedByANewOne() async {
            let controller = makeController()
            servers[0].onEvent?(.failed(.portInUse))
            XCTAssertNil(controller.server, "a dead server kept here blocks every later start")
            XCTAssertEqual(controller.status, .retrying(.portInUse))

            await waitFor(self.servers.count == 2, timeout: .seconds(5))
            XCTAssertEqual(servers.count, 2)
            XCTAssertEqual(controller.status, .retrying(.portInUse), "shown until the new one listens")
            servers.last?.onEvent?(.listening)
            XCTAssertEqual(controller.status, .running)
        }

        func testItGivesUpAfterTheLastRetry() async {
            let controller = makeController(failsAtOnce: .portInUse)
            await waitFor(controller.status == .gaveUp(.portInUse), timeout: .seconds(5))
            XCTAssertEqual(controller.status, .gaveUp(.portInUse))
            XCTAssertEqual(delays, RPCServerController.retryDelays)
            XCTAssertEqual(servers.count, RPCServerController.retryDelays.count + 1)
        }

        func testSwitchingItOffAndOnStartsOver() async {
            let controller = makeController(failsAtOnce: .other)
            await waitFor(controller.status == .gaveUp(.other), timeout: .seconds(5))
            let tried = servers.count
            isEnabled = false
            controller.apply()
            XCTAssertEqual(controller.status, .off)
            isEnabled = true
            controller.apply()
            XCTAssertEqual(servers.count, tried + 1)
            XCTAssertEqual(controller.status, .retrying(.other))
        }

        func testSwitchingItOffDuringTheWaitEndsIt() async {
            let controller = makeController(waits: true)
            servers[0].onEvent?(.failed(.portInUse))
            await waitFor(self.delays.count == 1, timeout: .seconds(5))
            isEnabled = false
            controller.apply()
            XCTAssertEqual(controller.status, .off)
            gate.open()
            try? await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(servers.count, 1)
        }

        /// A server that dies again and again shortly after it came up must not
        /// be started for ever; one that ran for long gets all its tries again.
        func testOnlyAServerThatRanForLongStartsTheCountAnew() async {
            let controller = makeController()
            for attempt in 1 ... 2 {
                servers.last?.onEvent?(.listening)
                servers.last?.onEvent?(.failed(.other))
                await waitFor(self.servers.count == attempt + 1, timeout: .seconds(5))
            }
            servers.last?.onEvent?(.listening)
            clock += RPCServerController.stableAfter
            servers.last?.onEvent?(.failed(.other))
            await waitFor(self.servers.count == 4, timeout: .seconds(5))
            XCTAssertEqual(delays, [.seconds(2), .seconds(5), .seconds(2)])
            withExtendedLifetime(controller) {}
        }

        /// The late word of a server that was switched off is not about the new one.
        func testAStoppedServerIsNotListenedTo() {
            let controller = makeController()
            isEnabled = false
            controller.apply()
            XCTAssertTrue(servers[0].isStopped)
            isEnabled = true
            controller.apply()
            servers[0].onEvent?(.failed(.other))
            XCTAssertEqual(controller.status, .starting)
        }

        // MARK: - The real server

        func testARealServerReportsThatItListensAndThatThePortIsTaken() async throws {
            let holder = DebugRPCServer(port: 0, token: "holder") { Data() }
            var holderEvents: [RPCServerEvent] = []
            holder.onEvent = { holderEvents.append($0) }
            holder.start()
            defer { holder.stop() }
            await waitFor(!holderEvents.isEmpty, timeout: regressionCeiling)
            XCTAssertEqual(holderEvents, [.listening])

            let loser = try DebugRPCServer(port: XCTUnwrap(holder.boundPort), token: "loser") { Data() }
            var events: [RPCServerEvent] = []
            loser.onEvent = { events.append($0) }
            loser.start()
            await waitFor(!events.isEmpty, timeout: regressionCeiling)
            XCTAssertEqual(events, [.failed(.portInUse)])
        }

        /// The state is handed in: no way was found to bring a loopback listener into it.
        func testAListenerThatWaitsCountsAsFailed() async {
            let server = DebugRPCServer(port: 0, token: "token") { Data() }
            var events: [RPCServerEvent] = []
            server.onEvent = { events.append($0) }
            server.start()
            await waitFor(!events.isEmpty, timeout: regressionCeiling)

            server.listenerChanged(to: .waiting(.posix(.ENETDOWN)))
            await waitFor(events.count == 2, timeout: regressionCeiling)
            XCTAssertEqual(events, [.listening, .failed(.other)])
        }

        func testARealServerThatCannotPublishItsTokenSaysSo() async {
            let blocker = makeTempFile(suffix: "-not-a-folder")
            XCTAssertTrue(FileManager.default.createFile(atPath: blocker.path, contents: Data()))
            let server = DebugRPCServer(port: 0, token: "unwritten", tokenFile: blocker.appendingPathComponent(".rpc-token")) { Data() }
            var events: [RPCServerEvent] = []
            server.onEvent = { events.append($0) }
            server.start()
            await waitFor(!events.isEmpty, timeout: regressionCeiling)
            XCTAssertEqual(events, [.failed(.other)])
        }

        // MARK: - Settings

        private func problemShown(_ status: RPCServerStatus) throws -> String? {
            let view = try IntegrationsSettingsView(settings: makeRPCTestState().settings).automationServer(status).inspect()
            return try? view.find(viewWithAccessibilityIdentifier: A11yID.automationAPIProblem).label().title().text().string()
        }

        func testSettingsSaysWhyTheServerIsNotRunning() throws {
            for status in [RPCServerStatus.off, .starting, .running] {
                XCTAssertNil(try problemShown(status))
            }
            XCTAssertEqual(try problemShown(.retrying(.portInUse)), "Not running: port 9876 is in use by another program. Trying again.")
            XCTAssertEqual(
                try problemShown(.gaveUp(.other)),
                "Not running: the server could not start. To try again, turn this off and on.",
            )
        }

        func testTheSettingsWindowPassesTheStatusOn() throws {
            XCTAssertTrue(try appSourceText("App/SettingsView.swift").contains(".automationServer(automationServer)"))
            XCTAssertTrue(
                try appSourceText("App/MeetingTranscriberApp.swift").contains(".automationServer(appState.rpcController.status)"),
            )
        }
    }
#endif
