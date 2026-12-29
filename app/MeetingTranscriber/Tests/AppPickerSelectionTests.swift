@testable import MeetingTranscriber
import XCTest

/// The selection stays pinned to the running process: a stale entry must not
/// send a dead PID to the recorder, and a relaunched or separate copy of the
/// same bundle is not silently substituted.
final class AppPickerSelectionTests: XCTestCase {
    private let chrome = RunningApp(id: 100, name: "Chrome", bundleIdentifier: "com.google.Chrome", icon: nil)
    private let safari = RunningApp(id: 200, name: "Safari", bundleIdentifier: "com.apple.Safari", icon: nil)

    func testSelectionStillRunningIsUnchanged() {
        XCTAssertEqual(
            AppPickerSelection.resolve(chrome, against: [chrome, safari]),
            chrome,
        )
    }

    func testRelaunchedAppWithNewPIDIsDropped() {
        let relaunched = RunningApp(id: 300, name: "Chrome", bundleIdentifier: "com.google.Chrome", icon: nil)
        XCTAssertNil(
            AppPickerSelection.resolve(chrome, against: [relaunched, safari]),
            "a new PID or another copy of the same bundle must be chosen explicitly",
        )
    }

    func testExitedAppIsDropped() {
        XCTAssertNil(AppPickerSelection.resolve(chrome, against: [safari]))
    }

    func testExitedAppWithoutABundleIsDroppedEvenWhenAnotherBundlelessAppRuns() {
        let detached = RunningApp(id: 100, name: "Tool", bundleIdentifier: nil, icon: nil)
        let otherDetached = RunningApp(id: 200, name: "OtherTool", bundleIdentifier: nil, icon: nil)
        XCTAssertNil(AppPickerSelection.resolve(detached, against: [otherDetached, safari]))
    }

    func testStillRunningBundlelessAppWithFreshIconIsKept() {
        let detached = RunningApp(id: 100, name: "Tool", bundleIdentifier: nil, icon: NSImage())
        let freshDetached = RunningApp(id: 100, name: "Tool", bundleIdentifier: nil, icon: NSImage())
        let resolved = AppPickerSelection.resolve(detached, against: [freshDetached, safari])
        XCTAssertEqual(resolved, freshDetached)
    }

    func testSecondInstanceOfSameBundleStaysSelectedAcrossRefresh() {
        let second = RunningApp(id: 200, name: "Chrome", bundleIdentifier: "com.google.Chrome", icon: NSImage())
        let freshFirst = RunningApp(id: 100, name: "Chrome", bundleIdentifier: "com.google.Chrome", icon: NSImage())
        let freshSecond = RunningApp(id: 200, name: "Chrome", bundleIdentifier: "com.google.Chrome", icon: NSImage())
        let resolved = AppPickerSelection.resolve(second, against: [freshFirst, freshSecond])
        XCTAssertEqual(resolved, freshSecond)
    }

    func testRecycledPIDWithDifferentBundleIsNotTreatedAsSameProcess() {
        let original = RunningApp(id: 100, name: "App", bundleIdentifier: "com.example.One", icon: nil)
        let unrelated = RunningApp(id: 100, name: "App", bundleIdentifier: "com.example.Two", icon: nil)
        XCTAssertNil(AppPickerSelection.resolve(original, against: [unrelated]))
    }

    func testRecycledPIDForBundlelessAppWithDifferentNameIsDropped() {
        let original = RunningApp(id: 100, name: "Tool", bundleIdentifier: nil, icon: nil)
        let unrelated = RunningApp(id: 100, name: "Other", bundleIdentifier: nil, icon: nil)
        XCTAssertNil(AppPickerSelection.resolve(original, against: [unrelated]))
    }

    func testNoSelectionStaysNil() {
        XCTAssertNil(AppPickerSelection.resolve(nil, against: [chrome, safari]))
    }

    /// A refreshed list whose entries are new instances of the same running
    /// apps (fresh icons) returns the fresh entry so `List(selection:)` keeps
    /// the row highlighted despite `NSImage` comparing by identity.
    func testSameProcessWithAFreshInstanceReturnsTheFreshInstance() {
        let freshChrome = RunningApp(id: 100, name: "Chrome", bundleIdentifier: "com.google.Chrome", icon: NSImage())
        let resolved = AppPickerSelection.resolve(chrome, against: [freshChrome])
        XCTAssertEqual(resolved, freshChrome)
    }
}
