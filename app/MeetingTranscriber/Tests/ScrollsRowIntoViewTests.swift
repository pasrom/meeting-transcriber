import AppKit
@testable import MeetingTranscriber
import XCTest

@MainActor
final class ScrollsRowIntoViewTests: XCTestCase {
    /// A form can take the asked row out of its page before the row scrolls. Such a row
    /// must not report the request as done, or the row that replaces it never scrolls.
    func testARowOutsideAPageKeepsItsRequestUntilItIsInOne() async {
        var scrolled = 0
        let row = ScrollsRowIntoView.Row(frame: NSRect(x: 0, y: 0, width: 100, height: 20))
        row.request = ScrollsRowIntoView(isPending: true, animated: false) { scrolled += 1 }
        await nextMainQueueTurn()
        XCTAssertEqual(scrolled, 0)
        XCTAssertNotNil(row.request)

        let page = NSScrollView(frame: NSRect(x: 0, y: 0, width: 100, height: 50))
        let document = NSView(frame: NSRect(x: 0, y: 0, width: 100, height: 400))
        page.documentView = document
        // Never shown.
        let window = NSWindow(contentRect: page.frame, styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = page
        // The row lies at the bottom, the page shows the top.
        page.contentView.setBoundsOrigin(NSPoint(x: 0, y: 350))
        document.addSubview(row)
        await nextMainQueueTurn()
        XCTAssertEqual(scrolled, 1)
        XCTAssertNil(row.request)
        XCTAssertEqual(page.contentView.bounds.minY, 0, "the row is in sight")
    }

    /// Behind everything that is queued already.
    private func nextMainQueueTurn() async {
        await withCheckedContinuation { turn in
            DispatchQueue.main.async { turn.resume() }
        }
    }
}
