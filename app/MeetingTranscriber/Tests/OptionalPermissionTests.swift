@testable import AudioTapLib
@testable import MeetingTranscriber
@testable import Pipeline
import XCTest

/// Screen Recording and Accessibility are optional: with Audio Recording allowed,
/// detected calls are recorded without them. How the app speaks of a missing one.
@MainActor
final class OptionalPermissionTests: XCTestCase {
    private let accessibilityOff = HealthCheckResult(screenRecording: .healthy, microphone: .healthy, accessibility: .denied)
    private let screenRecordingOff = HealthCheckResult(screenRecording: .denied, microphone: .healthy)

    func testAMissingOptionalPermissionIsNotAnnouncedAsAProblem() {
        XCTAssertEqual(screenRecordingOff.notificationTitle, "Optional Permission Off")
        XCTAssertEqual(accessibilityOff.notificationTitle, "Optional Permission Off")
        let both = HealthCheckResult(screenRecording: .denied, microphone: .healthy, accessibility: .denied)
        XCTAssertEqual(both.notificationTitle, "Optional Permissions Off")
    }

    func testAProblemIsStillAnnouncedAsOne() {
        for result in [
            HealthCheckResult(screenRecording: .healthy, microphone: .denied),
            HealthCheckResult(screenRecording: .denied, microphone: .denied),
            HealthCheckResult(screenRecording: .broken, microphone: .healthy),
        ] {
            XCTAssertEqual(result.notificationTitle, "Permission Problem", "\(result.problems)")
        }
    }

    func testTheNotificationSaysWhatIsMissingWithoutThePermission() {
        XCTAssertEqual(
            screenRecordingOff.notificationBody,
            "Screen Recording is off. Detected calls get no meeting title, the other side is recorded only if "
                + "Audio Recording is allowed, and Record App... does not work without a microphone "
                + "until a recording made while Screen Recording is off has heard an app.",
        )
        XCTAssertEqual(
            accessibilityOff.notificationBody,
            "Accessibility is off. Only the participant names in Teams need it.",
        )
    }

    func testADeniedMicrophoneSaysWhereToAllowIt() {
        XCTAssertEqual(
            HealthCheckResult(screenRecording: .healthy, microphone: .denied).notificationBody,
            "Microphone permission denied. Allow access in System Settings → Privacy & Security → Microphone.",
        )
    }

    func testTheControllerPostsTheTitleOfTheResult() {
        let notifier = RecordingNotifier()
        PermissionsController(notifier: notifier).handle(screenRecordingOff)
        XCTAssertEqual(notifier.calls.map(\.title), ["Optional Permission Off"])
    }

    /// The microphone is off in the settings, so its denial is not told, in the
    /// title either.
    func testTheTitleLeavesOutWhatTheSettingsDoNotUse() {
        let notifier = RecordingNotifier()
        let needs = { PermissionNeeds(microphone: false, accessibility: true) }
        let controller = PermissionsController(notifier: notifier, needs: needs)
        controller.handle(HealthCheckResult(screenRecording: .denied, microphone: .denied))
        XCTAssertEqual(notifier.calls.map(\.title), ["Optional Permission Off"])
        XCTAssertEqual(notifier.calls.map(\.body), [screenRecordingOff.notificationBody])
    }

    /// Nothing about the permission is wrong on a Mac without a microphone.
    func testAMissingMicrophoneIsNotAnnouncedAsAPermission() {
        let result = HealthCheckResult(screenRecording: .healthy, microphone: .noInputDevice)
        XCTAssertEqual(result.notificationTitle, "No Microphone Connected")
        let withFault = HealthCheckResult(screenRecording: .broken, microphone: .noInputDevice)
        XCTAssertEqual(withFault.notificationTitle, "Permission Problem")
    }

    /// A fresh Mac mini: nothing is faulty, and the text starts with what the
    /// title is about.
    func testOptionalPermissionsThatAreOffDoNotChangeTheTitleOfAMissingMicrophone() {
        let result = HealthCheckResult(screenRecording: .denied, microphone: .noInputDevice, accessibility: .denied)
        XCTAssertEqual(result.notificationTitle, "No Microphone Connected")
        XCTAssertEqual(
            result.notificationBody.components(separatedBy: "\n").map { $0.prefix { $0 != "." } },
            ["No microphone is connected", "Screen Recording is off", "Accessibility is off"],
        )
    }

    /// Who pressed Record App... needs the way to turn it on, not what detected
    /// calls do without it.
    func testARefusedAppRecordingSaysWhereToAllowIt() {
        XCTAssertEqual(
            screenRecordingOff.recordingRefusalReason(for: .appOnly(pid: 1)),
            "Screen Recording is off, and recording an app without a microphone needs it. "
                + "Allow it in \(SystemSettingsPaths.screenRecording), or record an app with the microphone once: "
                + "if the app is heard, it works without Screen Recording from then on.",
        )
    }
}
