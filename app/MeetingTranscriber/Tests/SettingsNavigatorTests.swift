import AppKit
@testable import Core
@testable import MeetingTranscriber
import SwiftUI
import ViewInspector
import XCTest

/// Leading to a setting: its pane, its group, its row in view and lit up.
@MainActor
final class SettingsNavigatorTests: XCTestCase {
    func testRevealingASettingShowsItsPaneAndOpensItsGroup() throws {
        let settings = try makeIsolatedSettings()
        var announced: [String] = []
        let navigator = SettingsNavigator { announced.append($0) }

        navigator.reveal(.pollInterval, in: settings)

        XCTAssertEqual(settings.settingsPane, .meetings)
        XCTAssertTrue(navigator.isOpen(.meetingTiming))
        XCTAssertEqual(navigator.marked, .pollInterval)
        XCTAssertNil(navigator.foldToScrollTo, "two scrolls would fight each other")
        XCTAssertEqual(announced, ["Check for meetings every, Settings → Meetings → Detection"])
    }

    func testTheMarkGoesByItself() async throws {
        let navigator = SettingsNavigator(markDuration: .milliseconds(20)) { _ in }
        try navigator.reveal(.recordOnly, in: makeIsolatedSettings())
        await waitFor(navigator.marked == nil, timeout: .seconds(5))
        XCTAssertNil(navigator.marked)
    }

    /// The first mark's end must not put out the second.
    func testASecondSettingKeepsItsOwnTime() async throws {
        let settings = try makeIsolatedSettings()
        let navigator = SettingsNavigator(markDuration: .milliseconds(300)) { _ in }
        navigator.reveal(.recordOnly, in: settings)
        try await Task.sleep(for: .milliseconds(200))
        navigator.reveal(.autoWatch, in: settings)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(navigator.marked, .autoWatch)
    }

    func testTheHintOfARecordOnlyPaneLeadsToTheSwitch() throws {
        let settings = try makeIsolatedSettings()
        settings.recordOnly = true
        settings.settingsPane = .speakers
        let navigator = SettingsNavigator { _ in }
        try RecordOnlyHint(settings: settings, tab: .speakers).environment(navigator).inspect().find(ViewType.Button.self).tap()
        XCTAssertEqual(settings.settingsPane, .general)
        XCTAssertEqual(navigator.marked, .recordOnly)
    }

    // MARK: - In a window

    /// Each row lies far down its pane, one of them in a closed group. Both
    /// times the pane is built after the call, as when it was not selected.
    func testTheRowIsScrolledIntoView() throws {
        let settings = try makeIsolatedSettings()
        let navigator = SettingsNavigator { _ in }
        for setting in [SettingID.silenceWarningDelay, .silentTrackWatchdog] {
            navigator.reveal(setting, in: settings)
            try assertComesIntoView(AudioSettingsView(settings: settings).environment(navigator), setting)
        }
    }

    /// The pane is open already, and scrolled away by hand since.
    func testTheSameSettingIsScrolledToAgain() throws {
        let settings = try makeIsolatedSettings()
        let navigator = SettingsNavigator { _ in }
        let scrollView = try assertComesIntoView(AudioSettingsView(settings: settings).environment(navigator), .silenceWarningDelay) {
            navigator.reveal(.silenceWarningDelay, in: settings)
        }
        let found = scrollView.contentView.bounds.minY
        scrollView.contentView.setBoundsOrigin(.zero)
        navigator.reveal(.silenceWarningDelay, in: settings)
        pump { abs(scrollView.contentView.bounds.minY - found) < 1 }
        XCTAssertEqual(scrollView.contentView.bounds.minY, found, accuracy: 1)
    }

    @discardableResult
    private func assertComesIntoView(
        _ pane: some View, _ setting: SettingID, after action: () -> Void = {},
    ) throws -> NSScrollView {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 220), styleMask: [.titled], backing: .buffered, defer: false,
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: pane)
        window.orderFront(nil)
        addTeardownBlock { @MainActor in window.close() }
        let content = try XCTUnwrap(window.contentView)
        pump { content.descendants(of: NSScrollView.self).first?.documentView != nil }
        let scrollView = try XCTUnwrap(content.descendants(of: NSScrollView.self).first)
        pump(timeout: 0.2) { false }
        action()
        pump { scrollView.contentView.bounds.minY > 0 }
        pump(timeout: 0.6) { false }
        let row = try XCTUnwrap(content.descendants(of: SettingRowAnchor.self).first { $0.setting == setting }, "\(setting) is not drawn")
        let visible = scrollView.contentView.convert(scrollView.contentView.bounds, to: nil)
        XCTAssertTrue(visible.contains(row.convert(row.bounds, to: nil)), "\(setting) is out of sight")
        return scrollView
    }
}
