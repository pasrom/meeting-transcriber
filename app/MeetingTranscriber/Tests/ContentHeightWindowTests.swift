@testable import MeetingTranscriber
import SwiftUI
import XCTest

@Observable
private final class Rows {
    var count = 3
}

@MainActor
final class ContentHeightWindowTests: XCTestCase {
    // MARK: - The rule

    func testTheWindowIsAsTallAsItsContentWhereTheScreenHasRoom() {
        XCTAssertEqual(WindowRoom.contentHeight(ideal: 780, visible: 1352, titleBar: 32), 780)
        XCTAssertEqual(WindowRoom.contentHeight(ideal: 780, visible: 812, titleBar: 32), 780)
        XCTAssertEqual(WindowRoom.contentHeight(ideal: 779.25, visible: 812, titleBar: 32), 780)
    }

    func testOnASmallScreenTheTitleBarAndTheContentFillIt() {
        XCTAssertEqual(WindowRoom.contentHeight(ideal: 780, visible: 700, titleBar: 32), 668)
        XCTAssertEqual(WindowRoom.contentHeight(ideal: 780, visible: 0, titleBar: 32), 0)
    }

    /// A form that reports next to nothing must not leave a window nobody can enlarge.
    func testTheWindowIsNeverLowerThanSwiftUIWouldMakeIt() {
        XCTAssertEqual(WindowRoom.contentHeight(ideal: 12, visible: 1352, titleBar: 32), 450)
        XCTAssertEqual(WindowRoom.contentHeight(ideal: 12, visible: 400, titleBar: 32), 368)
    }

    func testTheWindowMovesUpOnlyAsFarAsItsBottomIsOutside() {
        let visible = NSRect(x: 0, y: 58, width: 1280, height: 700)
        XCTAssertEqual(WindowRoom.originY(of: NSRect(x: 9, y: 100, width: 540, height: 600), in: visible), 100)
        XCTAssertEqual(WindowRoom.originY(of: NSRect(x: 9, y: 58, width: 540, height: 700), in: visible), 58)
        XCTAssertEqual(WindowRoom.originY(of: NSRect(x: 9, y: -40, width: 540, height: 600), in: visible), 58)
        XCTAssertEqual(WindowRoom.originY(of: NSRect(x: 9, y: 58, width: 540, height: 900), in: visible), -142)
        XCTAssertEqual(WindowRoom.originY(of: NSRect(x: 9, y: 700, width: 540, height: 600), in: visible), 158)
    }

    // MARK: - In a window

    private struct Page: View {
        let rows: Rows

        var body: some View {
            VStack(spacing: 0) {
                Form { ForEach(0 ..< rows.count, id: \.self) { Text("Row \($0)") } }
                    .formStyle(.grouped)
                Text("Footer")
            }
            .frame(width: 540)
            .windowAsTallAsContent()
        }
    }

    private func makeWindow(_ rows: Rows, visible: NSRect = ScreenWindow.large) async -> ScreenWindow {
        let window = ScreenWindow(Page(rows: rows), visible: visible)
        // The window's first look at its screen is queued. Later it would hide
        // whether a resize is noticed.
        await withCheckedContinuation { next in DispatchQueue.main.async { next.resume() } }
        // Everything in sight, or all the screen has.
        await waitFor(!window.scrolls || window.frame.height == visible.height)
        return window
    }

    func testTheWindowFollowsItsContentAndKeepsItsTitleBar() async {
        let rows = Rows()
        let window = await makeWindow(rows)
        defer { window.close() }
        XCTAssertFalse(window.scrolls)
        window.setFrameTopLeftPoint(NSPoint(x: ScreenWindow.away, y: 1300))
        let before = window.frame

        rows.count = 20
        await waitFor(window.frame.height > before.height)
        XCTAssertGreaterThan(window.frame.height, before.height)
        XCTAssertFalse(window.scrolls)
        XCTAssertEqual(window.frame.maxY, 1300)
    }

    func testTheWindowGrowsUpwardsAtTheBottomOfTheScreen() async {
        let rows = Rows()
        rows.count = 14
        let window = await makeWindow(rows)
        defer { window.close() }
        window.setFrameOrigin(NSPoint(x: ScreenWindow.away, y: 205))
        let before = window.frame

        rows.count = 20
        await waitFor(window.frame.height > before.height)
        XCTAssertGreaterThan(window.frame.height, before.height)
        XCTAssertEqual(window.frame.minY, 200)
        XCTAssertFalse(window.scrolls)
    }

    func testOnASmallScreenTheWindowFillsItAndTheMiddleScrolls() async {
        let rows = Rows()
        rows.count = 40
        let window = await makeWindow(rows, visible: ScreenWindow.small)
        defer { window.close() }
        await waitFor(window.frame.minY == 200)
        XCTAssertEqual(window.frame.height, 712)
        XCTAssertEqual(window.frame.minY, 200)
        XCTAssertTrue(window.scrolls)
    }

    /// Which screen it will be on is not known yet. Growing later is a smaller jump
    /// than opening taller than the screen.
    func testItsFirstHeightFitsTheSmallestScreen() async throws {
        let rows = Rows()
        rows.count = 30
        let window = ScreenWindow(Page(rows: rows), visible: ScreenWindow.large, others: [ScreenWindow.small])
        defer { window.close() }
        let titleBar = window.frame.height - window.contentLayoutRect.height
        XCTAssertEqual(try XCTUnwrap(window.contentView).fittingSize.height, 712 - titleBar)
        await waitFor(window.frame.height > 712)
        XCTAssertGreaterThan(window.frame.height, 712)
        XCTAssertFalse(window.scrolls)
    }

    /// Between two screens a move can change which one counts, and that one can ask
    /// for a move back.
    func testAMoveThatChangesTheScreenIsNotAnsweredWithAnother() async {
        let window = await makeWindow(Rows())
        defer { window.close() }
        let screens = [ScreenWindow.large, ScreenWindow.large.offsetBy(dx: 0, dy: 1600)]
        var moves = 0
        window.whenMoved = { [weak window] in
            moves += 1
            // Far enough to tell, and an end for the case that nobody else makes one.
            if moves < 20 { window?.show(on: screens[(moves + 1) % 2], posting: NSWindow.didChangeScreenNotification) }
        }
        window.show(on: screens[1], posting: NSWindow.didChangeScreenNotification)
        XCTAssertEqual(moves, 1)
    }

    /// Moved to another screen, or the Dock went away on this one.
    func testWithMoreRoomTheWindowTakesIt() async {
        for change in [NSWindow.didChangeScreenNotification, NSApplication.didChangeScreenParametersNotification] {
            await assertTheWindowTakesTheRoom(after: change)
        }
    }

    private func assertTheWindowTakesTheRoom(after change: Notification.Name) async {
        let rows = Rows()
        rows.count = 30
        let window = await makeWindow(rows, visible: ScreenWindow.small)
        defer { window.close() }
        await waitFor(window.frame.height == 712)
        window.show(on: ScreenWindow.large, posting: change)
        await waitFor(window.frame.height > 712)
        XCTAssertGreaterThan(window.frame.height, 712, change.rawValue)
        XCTAssertFalse(window.scrolls, change.rawValue)
    }
}

/// A window that is never shown, on a screen of any size. Its place is far from every
/// real screen, so the ones of the machine have no part in a test. It starts with the
/// 540 x 450 points that SwiftUI gives a window whose content has no height of its own.
final class ScreenWindow: NSWindow {
    static let away: CGFloat = -9000
    static let large = NSRect(x: away, y: 200, width: 3440, height: 1352)
    /// 1280 x 800 without the menu bar and the Dock.
    static let small = NSRect(x: away, y: 200, width: 1280, height: 712)

    var whenMoved: (() -> Void)?
    private var roomOnScreen: NSRect

    init(_ page: some View, visible: NSRect, others: [NSRect] = []) {
        roomOnScreen = visible
        super.init(
            contentRect: NSRect(x: Self.away, y: 300, width: 540, height: 450),
            styleMask: [.titled, .closable], backing: .buffered, defer: false,
        )
        isReleasedWhenClosed = false
        let room = ScreenRoom(
            visibleFrame: { ($0 as? Self)?.roomOnScreen },
            allVisibleFrames: { [visible] + others },
        )
        contentView = NSHostingView(rootView: page.environment(\.screenRoom, room))
        layoutIfNeeded()
    }

    override func constrainFrameRect(_ frame: NSRect, to _: NSScreen?) -> NSRect {
        frame
    }

    override func setFrameOrigin(_ point: NSPoint) {
        super.setFrameOrigin(point)
        whenMoved?()
    }

    func show(on visible: NSRect, posting change: Notification.Name) {
        roomOnScreen = visible
        NotificationCenter.default.post(name: change, object: self)
    }
}

extension NSWindow {
    /// Whether a part of the page is out of sight.
    var scrolls: Bool {
        guard let page, let document = page.documentView else { return false }
        let insets = page.contentInsets
        return document.frame.height > page.contentView.bounds.height - insets.top - insets.bottom + 0.5
    }

    /// The part that can scroll.
    var page: NSScrollView? {
        contentView.flatMap(Self.scrollView)
    }

    private static func scrollView(in view: NSView) -> NSScrollView? {
        (view as? NSScrollView) ?? view.subviews.lazy.compactMap(scrollView).first
    }
}
