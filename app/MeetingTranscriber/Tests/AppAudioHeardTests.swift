@testable import Audio
import AudioTapLib
@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline
import XCTest

/// An app recorded without a microphone needs Screen Recording, until a
/// recording has heard an app without it: that proves Audio Recording.
@MainActor
final class AppAudioHeardTests: XCTestCase {
    private let screenRecordingOff = HealthCheckResult(screenRecording: .denied, microphone: .healthy)
    private let silentSinceStart = ChannelSignalAges(secondsSinceLastBuffer: 0, secondsSinceLastEnergy: nil)
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    private func makeDefaults() throws -> UserDefaults {
        let suite = "AppAudioHeardTests-\(getpid())-\(UUID().uuidString)"
        addTeardownBlock { DefaultsSuite.remove(suite) }
        return try XCTUnwrap(DefaultsSuite.open(suite))
    }

    // MARK: - What it decides

    func testItLiftsOnlyTheScreenRecordingRefusalOfAnAppOnlyRecording() {
        let bothOff = HealthCheckResult(screenRecording: .denied, microphone: .denied)
        XCTAssertNotNil(bothOff.recordingRefusalReason(for: .appOnly(pid: 1), appAudioWasHeard: false))
        XCTAssertNil(bothOff.recordingRefusalReason(for: .appOnly(pid: 1), appAudioWasHeard: true))
        XCTAssertEqual(bothOff.recordingBlockers(for: .appAndMic(pid: 1), appAudioWasHeard: true), [.microphoneDenied])
        XCTAssertEqual(bothOff.recordingBlockers(for: .micOnly, appAudioWasHeard: true), [.microphoneDenied])
    }

    // MARK: - When it is set

    private func makePermissions(
        _ store: AppAudioHeardStore, health: HealthCheckResult?, probe: @escaping () -> PermissionStatus = { .denied },
    ) -> PermissionsController {
        let permissions = PermissionsController(notifier: SilentNotifier(), appAudioHeard: store, probeScreenRecording: probe)
        if let health { permissions.handle(health) }
        return permissions
    }

    /// One tick of a recording, and whether it left the proof in the preferences.
    private func isRemembered(
        health: HealthCheckResult?, channels: CapturedChannels = .micAndApp, appAges: ChannelSignalAges = .deliveringSignalNow,
    ) throws -> Bool {
        let store = try AppAudioHeardStore(defaults: makeDefaults())
        let permissions = makePermissions(store, health: health)
        let channelHealth = ChannelHealthController(notifier: SilentNotifier(), debounceSeconds: { 90 }, indicatorEnabled: { true })
        channelHealth.onAppAudioHeard = { permissions.noteAppAudioHeard() }
        let recorder = MockRecorder()
        recorder.appSignalAges = appAges
        channelHealth.simulateStartForTests(channels: channels)
        channelHealth.applyTick(recorder: recorder, now: now)
        return store.wasHeard
    }

    func testAnAppHeardWithoutScreenRecordingIsRemembered() throws {
        XCTAssertTrue(try isRemembered(health: screenRecordingOff))
        XCTAssertTrue(try isRemembered(health: screenRecordingOff, channels: .appOnly))
    }

    /// What a tap without a permission delivers.
    func testZerosAreNoProof() throws {
        XCTAssertFalse(try isRemembered(health: screenRecordingOff, appAges: silentSinceStart))
        XCTAssertFalse(try isRemembered(health: screenRecordingOff, appAges: .unknown))
    }

    /// Screen Recording lets the tap hear as well, so once it is off again this
    /// would have said nothing.
    func testAnAppHeardWithScreenRecordingIsNoProof() throws {
        XCTAssertFalse(try isRemembered(health: .allHealthy))
        XCTAssertFalse(try isRemembered(health: nil), "no check has answered yet")
    }

    func testARecordingWithoutAnAppChannelIsNoProof() throws {
        XCTAssertFalse(try isRemembered(health: screenRecordingOff, channels: .micOnly))
    }

    /// Allowed in System Settings while the app stayed in the background: the
    /// last check still says off. Asked once, though each tick reports the app.
    func testScreenRecordingAllowedSinceTheLastCheckIsNoProof() throws {
        let store = try AppAudioHeardStore(defaults: makeDefaults())
        var probes = 0
        let permissions = makePermissions(store, health: screenRecordingOff) {
            probes += 1
            return .healthy
        }
        permissions.noteAppAudioHeard()
        permissions.noteAppAudioHeard()
        XCTAssertFalse(store.wasHeard)
        XCTAssertEqual(permissions.health, .allHealthy)
        XCTAssertEqual(probes, 1)
    }

    /// Found allowed, so taken away again is news.
    func testScreenRecordingTakenAwayAgainIsReportedAgain() throws {
        let notifier = RecordingNotifier()
        let store = try AppAudioHeardStore(defaults: makeDefaults())
        let permissions = PermissionsController(notifier: notifier, appAudioHeard: store) { .healthy }
        permissions.handle(screenRecordingOff)
        permissions.noteAppAudioHeard()
        permissions.handle(screenRecordingOff)
        XCTAssertEqual(notifier.calls.count, 2)
    }

    /// The app reads it from the preferences of its settings.
    func testTheAppKnowsItAtTheNextLaunch() throws {
        let settings = try AppSettings(defaults: makeDefaults())
        settings.appAudioHeardStore.note()
        let state = try AppState(pipelineEnvironment: makeIsolatedPipelineEnvironment(), settings: settings)
        XCTAssertTrue(state.permissions.appAudioWasHeard)
    }

    /// The welcome window says "Works" by the same samples, so it counts, a
    /// sound too quiet for that included.
    func testTheTestRecordingCounts() async throws {
        for (energy, isProof) in [(0.0, true), (nil, false)] {
            let store = try AppAudioHeardStore(defaults: makeDefaults())
            let state = try AppState(
                pipelineEnvironment: makeIsolatedPipelineEnvironment(), settings: makeIsolatedSettings(),
                permissions: makePermissions(store, health: screenRecordingOff),
            )
            let session = FakeLiveCaptureSession()
            session.appLevelDBFS = -90
            session.appSignalAges = ChannelSignalAges(secondsSinceLastBuffer: 0, secondsSinceLastEnergy: energy)
            let test = state.makeRecordingTest(
                ensureMicAccess: { true },
                playSound: { PlayingTestSound(pid: 4711) {} },
                makeSession: { _ in session },
            )
            test.start()
            await waitFor(test.phase != .preparing, timeout: .seconds(5))
            test.cancel()
            XCTAssertEqual(store.wasHeard, isProof)
        }
    }

    // MARK: - The start

    /// The first recording has the microphone and hears the app; the second,
    /// of the app alone, was refused before it.
    func testAnAppIsRecordedAloneOnceARecordingHasHeardOne() async throws {
        let defaults = try makeDefaults()
        let permissions = makePermissions(AppAudioHeardStore(defaults: defaults), health: nil)
        let recorder = makeMockRecorder()
        let makeRecorder: @MainActor () -> any RecordingProvider = { recorder }
        let controller = try makeWatchingController(
            logDir: makeTempDirectory(prefix: "AppAudioHeardTests"), noMic: true,
            permissionHealth: screenRecordingOff, permissions: permissions, makeRecorder: makeRecorder,
        )
        addTeardownBlock { await controller.stopManualRecording() }
        func recordApp() async throws -> ManualRecordingStartResult {
            let request = ManualRecordingRequest.app(pid: getpid(), appName: "Chrome", title: "Standup")
            return try await XCTUnwrap(controller.beginManualRecording(request)).value
        }
        let refused = try await recordApp()
        XCTAssertEqual(refused, .permissionRefused)

        controller.settings.noMic = false
        let besideTheMicrophone = try await recordApp()
        XCTAssertEqual(besideTheMicrophone, .started)
        await waitFor(permissions.appAudioWasHeard, timeout: .seconds(5))
        await controller.stopManualRecording()

        controller.settings.noMic = true
        let alone = try await recordApp()
        XCTAssertEqual(alone, .started)
        XCTAssertEqual(controller.watchLoop?.activeRecordingSource, .appOnly(pid: getpid()))
    }
}
