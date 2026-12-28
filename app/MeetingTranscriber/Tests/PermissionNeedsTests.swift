import AudioTapLib
@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline
import XCTest

/// A permission the settings make no use of is no problem to report, and a Mac
/// without a microphone has no permission to toggle.
@MainActor
final class PermissionNeedsTests: XCTestCase {
    private let accessibilityOff = HealthCheckResult(screenRecording: .healthy, microphone: .healthy, accessibility: .denied)
    private let microphoneOff = HealthCheckResult(screenRecording: .healthy, microphone: .denied)
    private let allOff = HealthCheckResult(screenRecording: .denied, microphone: .denied, accessibility: .denied)

    // MARK: - What is needed

    func testTheDefaultSettingsNeedEverything() throws {
        XCTAssertEqual(try PermissionNeeds(makeRPCTestState().settings), .all)
    }

    func testScreenRecordingIsAlwaysReported() {
        let limited = allOff.limited(to: PermissionNeeds(microphone: false, accessibility: false))
        XCTAssertEqual(limited.problems, [.screenRecordingDenied])
    }

    // MARK: - The badge, through AppState

    /// At once, without a new check: the next one comes with an activation.
    func testTheBadgeFollowsTheTeamsSetting() throws {
        let state = try makeRPCTestState()
        state.permissions.handle(accessibilityOff)
        XCTAssertTrue(state.hasPermissionProblem)

        state.settings.watchTeams = false
        XCTAssertFalse(state.hasPermissionProblem)
        XCTAssertEqual(state.currentBadge, .inactive)

        state.settings.watchTeams = true
        XCTAssertTrue(state.hasPermissionProblem)
        XCTAssertEqual(state.currentBadge, .error)
    }

    func testTheBadgeFollowsTheMicrophoneSetting() throws {
        let state = try makeRPCTestState()
        state.permissions.handle(microphoneOff)
        XCTAssertTrue(state.hasPermissionProblem)

        state.settings.noMic = true
        XCTAssertFalse(state.hasPermissionProblem)
        XCTAssertEqual(state.currentBadge, .inactive)
    }

    #if !APPSTORE
        /// The aggregates go with the badge, the single answers stay what macOS said.
        func testTheAutomationAPIKeepsTheTrueStates() throws {
            let state = try makeRPCTestState()
            state.settings.noMic = true
            state.settings.watchTeams = false
            state.permissions.handle(HealthCheckResult(screenRecording: .healthy, microphone: .denied, accessibility: .denied))

            let health = state.rpcStateSnapshot().permissionHealth
            XCTAssertEqual(health.microphone, "denied")
            XCTAssertEqual(health.accessibility, "denied")
            XCTAssertTrue(health.isHealthy)
            XCTAssertTrue(state.watchStatusDTO().permissionsHealthy)

            state.settings.noMic = false
            XCTAssertFalse(state.rpcStateSnapshot().permissionHealth.isHealthy)
            XCTAssertFalse(state.watchStatusDTO().permissionsHealthy)
        }
    #endif

    // MARK: - The notification

    private func controller(_ notifier: RecordingNotifier, needs: @escaping () -> PermissionNeeds) -> PermissionsController {
        PermissionsController(notifier: notifier, needs: needs)
    }

    func testOnlyWhatIsNeededIsAnnounced() {
        let notifier = RecordingNotifier()
        let controller = controller(notifier) { PermissionNeeds(microphone: true, accessibility: false) }
        controller.handle(accessibilityOff)
        XCTAssertTrue(notifier.calls.isEmpty)

        controller.handle(allOff)
        XCTAssertEqual(notifier.calls.count, 1)
        XCTAssertTrue(notifier.calls.first?.body.contains("Microphone") ?? false)
        XCTAssertFalse(notifier.calls.first?.body.contains("Accessibility") ?? true)
    }

    /// Teams switched on later: the user has not been told yet.
    func testAPermissionThatBecomesNeededIsNewsAtTheNextCheck() {
        let notifier = RecordingNotifier()
        var needs = PermissionNeeds(microphone: true, accessibility: false)
        let controller = controller(notifier) { needs }
        controller.handle(accessibilityOff)
        needs = .all
        controller.handle(accessibilityOff)
        XCTAssertEqual(notifier.calls.count, 1)
        controller.handle(accessibilityOff)
        XCTAssertEqual(notifier.calls.count, 1)
    }

    /// Teams switched off: the microphone was announced before.
    func testAPermissionNoLongerNeededDoesNotAnnounceTheRestAgain() {
        let notifier = RecordingNotifier()
        var needs = PermissionNeeds.all
        let controller = controller(notifier) { needs }
        controller.handle(allOff)
        needs = PermissionNeeds(microphone: true, accessibility: false)
        controller.handle(allOff)
        XCTAssertEqual(notifier.calls.count, 1)
    }

    /// A refusal at the prompt of a start is told by the start.
    func testARefusalToldByAStartIsNotAnnouncedByTheNextCheck() {
        let notifier = RecordingNotifier()
        let controller = controller(notifier) { .all }
        controller.handle(HealthCheckResult(screenRecording: .healthy, microphone: .notDetermined))
        XCTAssertTrue(controller.noteMicrophoneAnswer(granted: false))
        controller.handle(microphoneOff)
        XCTAssertTrue(notifier.calls.isEmpty)
    }

    /// Whether a recording may start does not depend on what is reported.
    func testARecordingIsStillJudgedByTheTrueState() {
        let controller = controller(RecordingNotifier()) { PermissionNeeds(microphone: false, accessibility: false) }
        controller.handle(microphoneOff)
        XCTAssertEqual(controller.health?.recordingBlockers(for: .micOnly), [.microphoneDenied])
        XCTAssertEqual(controller.reportedHealth?.isHealthy, true)
    }

    // MARK: - No input device

    func testAMacWithoutAMicrophoneIsNotToldToToggleThePermission() {
        let result = HealthCheckResult(screenRecording: .healthy, microphone: .noInputDevice)
        XCTAssertEqual(result.problems, [.microphoneMissing])
        XCTAssertEqual(
            result.notificationBody,
            "No microphone is connected. Connect one, or turn on \"No microphone (app audio only)\" in Settings → "
                + "\(SettingsTab.audio.label).",
        )
        XCTAssertFalse(result.notificationBody.contains("toggle"))
        XCTAssertEqual(result.logSummary, "microphone=no-input-device")
        XCTAssertNotNil(result.recordingRefusalReason(for: .micOnly), "nothing would be recorded, as before")
        XCTAssertNil(result.recordingRefusalReason(for: .appOnly(pid: 1)))
        XCTAssertTrue(result.limited(to: PermissionNeeds(microphone: false, accessibility: true)).isHealthy)
    }

    /// No permission is missing, so the refusal must not speak of one, nor send
    /// a microphone recording to a setting that refuses it as well.
    func testARecordingRefusedWithoutAMicrophoneSaysWhatIsWrong() {
        let result = HealthCheckResult(screenRecording: .denied, microphone: .noInputDevice)
        XCTAssertEqual(
            result.recordingRefusal(for: .micOnly)?.localizedDescription,
            "No microphone is connected. Connect one to record it.",
        )
        XCTAssertEqual(
            result.recordingRefusal(for: .appAndMic(pid: 1))?.localizedDescription,
            "No microphone is connected. Connect one, or turn on \"No microphone (app audio only)\" in Settings → "
                + "\(SettingsTab.audio.label).",
        )
        for status in [PermissionStatus.denied, .broken] {
            let text = HealthCheckResult(screenRecording: .healthy, microphone: status)
                .recordingRefusal(for: .micOnly)?.localizedDescription
            XCTAssertEqual(text?.hasPrefix("Permission problem: Microphone"), true, "\(status)")
        }
        XCTAssertNil(HealthCheckResult.allHealthy.recordingRefusal(for: .micOnly))
    }
}
