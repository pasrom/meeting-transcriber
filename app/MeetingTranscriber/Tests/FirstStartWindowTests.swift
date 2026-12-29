import AppKit
@testable import MeetingTranscriber
import XCTest

@MainActor
final class FirstStartWindowTests: XCTestCase {
    private var suite = ""
    private var defaults = UserDefaults()
    private var endedTests = 0

    override func setUp() async throws {
        try await super.setUp()
        suite = "FirstStartWindow-\(getpid())-\(UUID().uuidString)"
        defaults = try XCTUnwrap(DefaultsSuite.open(suite))
    }

    override func tearDown() async throws {
        DefaultsSuite.remove(suite)
        try await super.tearDown()
    }

    private func makeWindow() -> FirstStartWindow {
        FirstStartWindow(defaults: defaults) { self.endedTests += 1 }
    }

    private func closing(_ id: String) -> Notification {
        let window = NSWindow()
        window.isReleasedWhenClosed = false
        window.identifier = NSUserInterfaceItemIdentifier(id)
        return Notification(name: NSWindow.willCloseNotification, object: window)
    }

    func testAnExistingUserNeverSeesIt() {
        let window = makeWindow()
        XCTAssertFalse(window.opensAtLaunch)
        XCTAssertFalse(window.mayStayOpen, "one that macOS restored closes again")
    }

    func testItOpensAtEveryLaunchUntilItWasClosed() {
        defaults = InMemoryDefaults()
        defaults.set(true, forKey: FirstStartWindow.pendingKey)
        XCTAssertTrue(makeWindow().opensAtLaunch)
        let window = makeWindow()
        XCTAssertTrue(window.opensAtLaunch)
        window.windowWillClose(closing(FirstStartWindow.id))
        XCTAssertEqual(endedTests, 1)
        XCTAssertFalse(window.opensAtLaunch)
        XCTAssertFalse(makeWindow().opensAtLaunch)
    }

    /// macOS can offer to quit and reopen the app once audio recording is allowed,
    /// which is in the middle of the test.
    func testAQuitWithTheWindowOpenDoesNotCountAsClosing() {
        defaults.set(true, forKey: FirstStartWindow.pendingKey)
        let window = makeWindow()
        window.appWillQuit()
        XCTAssertEqual(endedTests, 1, "at the quit, whenever the window closes")
        window.windowWillClose(closing(FirstStartWindow.id))
        XCTAssertTrue(makeWindow().opensAtLaunch)
    }

    /// Before the reply: AppKit closes the windows only after it.
    func testAQuitIsAnnouncedBeforeItIsAnswered() {
        let announced = expectation(forNotification: .appWillQuit, object: nil)
        _ = AppDelegate().shouldTerminate(replyingTo: QuitTestSender())
        wait(for: [announced], timeout: 0)
    }

    func testAnotherWindowThatClosesDoesNotCount() {
        defaults.set(true, forKey: FirstStartWindow.pendingKey)
        let window = makeWindow()
        window.windowWillClose(closing("settings"))
        XCTAssertEqual(endedTests, 0)
        XCTAssertTrue(window.opensAtLaunch)
    }

    func testOneThatSettingsAskedForStaysOpenUntilItIsClosed() {
        let window = makeWindow()
        window.request()
        XCTAssertTrue(window.mayStayOpen)
        XCTAssertFalse(window.opensAtLaunch)
        window.windowWillClose(closing(FirstStartWindow.id))
        XCTAssertFalse(window.mayStayOpen)
    }
}
