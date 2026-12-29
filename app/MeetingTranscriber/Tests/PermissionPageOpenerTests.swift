@testable import MeetingTranscriber
import XCTest

/// Whether a click on a permission's link asks macOS, opens the page, or both.
/// No live call: the hooks, the dialogs on screen and the opening are stand-ins.
@MainActor
final class PermissionPageOpenerTests: XCTestCase {
    private final class Mac {
        var log: [String] = []
        var dialogs: Set<Int> = []
        var raisesDialog = false
        /// How often the opener looks before the dialog is up.
        var looksUntilDialog = 0
        /// Whether macOS is asked: not for a granted permission, say.
        var asks = true
        var pauses = 0
        /// Clicked once while the opener waits.
        var clickWhileWaiting: (() async -> Void)?
    }

    private func opener(on mac: Mac) -> PermissionPageOpener {
        var hooks = PermissionHooks.standIn()
        hooks.requestScreenRecording = {
            if mac.asks { mac.log.append("ask for screen recording") }
            return mac.asks
        }
        hooks.requestAccessibility = {
            if mac.asks { mac.log.append("ask for accessibility") }
            return mac.asks
        }
        return PermissionPageOpener(hooks: hooks, dialogs: { mac.dialogs }, pause: {
            mac.pauses += 1
            let click = mac.clickWhileWaiting
            mac.clickWhileWaiting = nil
            await click?()
            guard mac.raisesDialog else { return }
            mac.looksUntilDialog -= 1
            if mac.looksUntilDialog <= 0 { mac.dialogs.insert(mac.log.count) }
        }, open: { mac.log.append("open \($0)") })
    }

    private let panes: [(SystemSettingsPane, ask: String)] = [
        (.screenCapture, "ask for screen recording"), (.accessibility, "ask for accessibility"),
    ]

    /// The page would lie in front of the dialog and hide it.
    func testTheFirstClickLeavesTheFieldToTheDialogOfMacOSAndTheNextOpensThePage() async {
        for (pane, ask) in panes {
            let mac = Mac()
            mac.raisesDialog = true
            mac.looksUntilDialog = 5
            let opener = opener(on: mac)
            await opener.lead(to: pane)
            XCTAssertEqual(mac.log, [ask])
            await opener.lead(to: pane)
            XCTAssertEqual(mac.log, [ask, "open \(pane)"])
        }
    }

    /// After a refusal in an earlier session macOS raises no dialog for Screen
    /// Recording, and a click without any effect would be the old fault again.
    func testThePageOpensWhereMacOSRaisesNoDialog() async {
        for (pane, ask) in panes {
            let mac = Mac()
            let opener = opener(on: mac)
            await opener.lead(to: pane)
            XCTAssertEqual(mac.log, [ask, "open \(pane)"])
            await opener.lead(to: pane)
            XCTAssertEqual(mac.log, [ask, "open \(pane)", "open \(pane)"], "the next click")
        }
    }

    /// Such as the one a start of watching raised.
    func testADialogThatWasUpBeforeTheClickIsNoAnswerToIt() async {
        let mac = Mac()
        mac.dialogs = [7]
        await opener(on: mac).lead(to: .screenCapture)
        XCTAssertEqual(mac.log, ["ask for screen recording", "open screenCapture"])
    }

    /// Granted, or asked before in this session: there is no dialog to wait for.
    func testThePageOpensWithoutAWaitWhereMacOSWasNotAsked() async {
        for (pane, _) in panes {
            let mac = Mac()
            mac.asks = false
            await opener(on: mac).lead(to: pane)
            XCTAssertEqual(mac.log, ["open \(pane)"])
            XCTAssertEqual(mac.pauses, 0)
        }
    }

    /// It would open the page in front of the dialog that is about to come.
    func testASecondClickOnTheSameRowDuringTheWaitDoesNothing() async {
        for (pane, ask) in panes {
            let mac = Mac()
            mac.raisesDialog = true
            mac.looksUntilDialog = 3
            let opener = opener(on: mac)
            mac.clickWhileWaiting = { await opener.lead(to: pane) }
            await opener.lead(to: pane)
            XCTAssertEqual(mac.log, [ask])
        }
    }

    func testAClickOnTheMicrophoneDuringTheWaitTakesOver() async {
        let mac = Mac()
        let opener = opener(on: mac)
        mac.clickWhileWaiting = { await opener.lead(to: .microphone) }
        await opener.lead(to: .screenCapture)
        XCTAssertEqual(mac.log, ["ask for screen recording", "open microphone"])
    }

    /// The row left behind works again at the next click.
    func testAClickOnAnotherAskingRowDuringTheWaitTakesOver() async {
        let mac = Mac()
        let opener = opener(on: mac)
        mac.clickWhileWaiting = { await opener.lead(to: .accessibility) }
        await opener.lead(to: .screenCapture)
        let expected = ["ask for screen recording", "ask for accessibility", "open accessibility"]
        XCTAssertEqual(mac.log, expected)
        await opener.lead(to: .screenCapture)
        XCTAssertEqual(mac.log, expected + ["open screenCapture"])
    }

    func testEachPermissionIsAskedAboutOnItsOwn() async {
        let mac = Mac()
        let opener = opener(on: mac)
        await opener.lead(to: .screenCapture)
        await opener.lead(to: .accessibility)
        XCTAssertEqual(mac.log, [
            "ask for screen recording", "open screenCapture", "ask for accessibility", "open accessibility",
        ])
    }

    func testTheMicrophoneIsNotAskedAbout() async {
        let mac = Mac()
        await opener(on: mac).lead(to: .microphone)
        XCTAssertEqual(mac.log, ["open microphone"])
    }
}
