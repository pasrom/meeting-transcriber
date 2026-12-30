#if !APPSTORE
    @testable import Automation
    import XCTest

    final class DebugRPCServerScreenshotTests: XCTestCase {
        /// A sheet over Settings can show an address or a whole path, which the
        /// window itself leaves out for this route.
        func testTheScreenshotLeavesOutTheSheetsOfTheWindow() {
            let config = DebugRPCServer.screenshotConfiguration(size: CGSize(width: 300, height: 200), scale: 2)
            XCTAssertFalse(config.includeChildWindows)
            XCTAssertEqual([config.width, config.height], [600, 400])
            XCTAssertFalse(config.showsCursor)
        }
    }
#endif
