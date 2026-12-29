import AudioTapLib
import AVFoundation
@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline
import ViewInspector
import XCTest

/// What the permission rows in Settings → General say about a permission that is
/// missing, and the way to it.
@MainActor
final class PermissionsSectionTextTests: XCTestCase {
    private static let openTitle = "Open System Settings\u{2026}"

    /// Where the clicks led. No live call: opening the page is a stand-in.
    private final class Clicks {
        var panes: [SystemSettingsPane] = []
    }

    private func row(
        _ label: String, _ status: PermissionsStatus, clicks: Clicks = Clicks(),
    ) throws -> InspectableView<ViewType.View<PermissionRow>> {
        let section = try PermissionsSection(
            status: .constant(status), showsAccessibility: true,
        ) { clicks.panes.append($0) }.inspect()
        return try XCTUnwrap(section.findAll(PermissionRow.self).first { try $0.actualView().label == label }, label)
    }

    private func offersPage(_ row: InspectableView<ViewType.View<PermissionRow>>) -> Bool {
        (try? row.find(button: Self.openTitle)) != nil
    }

    private func sign(_ row: InspectableView<ViewType.View<PermissionRow>>) throws -> String {
        try row.find(ViewType.Image.self).actualImage().name()
    }

    func testADeniedMicrophoneShowsTheWayToItsPane() throws {
        let clicks = Clicks()
        let denied = try row("Microphone", PermissionsStatus(microphone: .denied), clicks: clicks)
        XCTAssertNoThrow(try denied.find(text: "Denied"))
        try denied.find(button: Self.openTitle).tap()
        XCTAssertEqual(clicks.panes, [.microphone])
        XCTAssertEqual(try sign(denied), "xmark.circle.fill")
    }

    /// Before macOS has asked, its pane does not list the app.
    func testNoLinkWhereThereIsNothingToSwitchOn() throws {
        for microphone in [AVAuthorizationStatus.authorized, .notDetermined] {
            XCTAssertFalse(try offersPage(row("Microphone", PermissionsStatus(microphone: microphone))), "\(microphone.rawValue)")
        }
        let granted = PermissionsStatus(microphone: .authorized, screenRecording: true, accessibility: true)
        for label in ["Screen Recording", "Accessibility"] {
            XCTAssertFalse(try offersPage(row(label, granted)), label)
        }
    }

    /// The row and the notification are about the same fact and may not disagree.
    func testAMissingOptionalPermissionReadsAsTheNotificationDoes() throws {
        for (label, problem) in [
            ("Screen Recording", PermissionProblem.screenRecordingDenied),
            ("Accessibility", .accessibilityDenied),
        ] {
            XCTAssertTrue(problem.isOptionalAndOff, label)
            let off = try row(label, PermissionsStatus(microphone: .authorized))
            let loss = problem.description.replacingOccurrences(of: "\(label) is off. ", with: "")
            XCTAssertEqual(try off.actualView().detail, "Off, optional. \(loss)")
            XCTAssertEqual(try sign(off), "exclamationmark.triangle.fill", label)
        }
    }

    /// The link in the row and the button in the help lead to the same page.
    func testTheLinkAndTheHelpOfAnOptionalPermissionLeadToItsPage() throws {
        for (label, pane) in [("Screen Recording", SystemSettingsPane.screenCapture), ("Accessibility", .accessibility)] {
            let clicks = Clicks()
            let off = try row(label, PermissionsStatus(microphone: .authorized), clicks: clicks)
            try off.find(button: Self.openTitle).tap()
            XCTAssertEqual(clicks.panes, [pane], "the link of \(label)")
            try off.actualView().helpContent.inspect().find(button: Self.openTitle).tap()
            XCTAssertEqual(clicks.panes, [pane, pane], "the help of \(label)")
        }
    }

    /// Nobody can switch it on in System Settings, so nothing leads there.
    func testARestrictedMicrophoneOffersNoWay() throws {
        let restricted = try row("Microphone", PermissionsStatus(microphone: .restricted))
        XCTAssertEqual(try restricted.actualView().detail, "Not allowed on this Mac, by its management or by Screen Time")
        XCTAssertEqual(try sign(restricted), "xmark.circle.fill")
        XCTAssertEqual(restricted.findAll(ViewType.Button.self).count, 0)
    }

    /// The help too leads to no page that does not list the app yet.
    func testTheRowAndItsHelpSayWhenMacOSAsksForTheMicrophone() throws {
        let notAsked = try row("Microphone", PermissionsStatus()).actualView()
        XCTAssertEqual(notAsked.detail, "macOS asks when watching or a recording starts")
        let help = try notAsked.helpContent.inspect()
        XCTAssertNoThrow(try help.find(text: "macOS asks for the microphone when watching or a recording starts."))
        XCTAssertEqual(help.findAll(ViewType.Button.self).count, 0)
    }

    func testTheAccessibilityHelpNamesThePageAsMacOSDoes() throws {
        XCTAssertEqual(
            try row("Accessibility", PermissionsStatus()).actualView().help,
            "\(SystemSettingsPaths.accessibility) → enable Meeting Transcriber",
        )
    }

    func testTheHelpButtonSaysWhatItIsAbout() throws {
        for label in ["Screen Recording", "Microphone", "Accessibility"] {
            let labels = try row(label, PermissionsStatus()).findAll(ViewType.Button.self)
                .compactMap { try? $0.accessibilityLabel().string() }
            XCTAssertEqual(labels, ["Help for \(label)"])
        }
    }

    func testNoTextHasALongDash() throws {
        for microphone in [AVAuthorizationStatus.authorized, .denied, .restricted, .notDetermined] {
            for granted in [true, false] {
                let status = PermissionsStatus(microphone: microphone, screenRecording: granted, accessibility: granted)
                for label in ["Screen Recording", "Microphone", "Accessibility"] {
                    let view = try row(label, status).actualView()
                    XCTAssertFalse((view.detail + view.help).contains { "\u{2013}\u{2014}".contains($0) }, view.detail)
                }
            }
        }
    }
}
