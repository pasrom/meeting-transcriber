@testable import MeetingTranscriber
import ViewInspector
import XCTest

@MainActor
final class AppPickerViewTests: XCTestCase {
    private struct MockAppsProvider: RunningAppsProvider {
        let apps: [RunningApp]

        func runningApps() -> [RunningApp] {
            apps
        }
    }

    private let testApps = [
        RunningApp(id: 100, name: "Chrome", bundleIdentifier: "com.google.Chrome", icon: nil),
        RunningApp(id: 200, name: "Safari", bundleIdentifier: "com.apple.Safari", icon: nil),
    ]

    private func makeState(_ apps: [RunningApp]) -> AppPickerState {
        AppPickerState(appsProvider: MockAppsProvider(apps: apps))
    }

    // MARK: - Buttons

    func testStartButtonExists() throws {
        let sut = AppPickerView(
            state: makeState(testApps),
            startWouldBeRefused: false,
            onStartRecording: { _, _, _ in },
            onCancel: {},
        )
        let body = try sut.inspect()
        XCTAssertNoThrow(try body.find(button: "Start Recording"))
    }

    func testStartButtonDisabledWithoutSelection() throws {
        let sut = AppPickerView(
            state: makeState(testApps),
            startWouldBeRefused: false,
            onStartRecording: { _, _, _ in },
            onCancel: {},
        )
        let body = try sut.inspect()
        let button = try body.find(button: "Start Recording")
        XCTAssertTrue(button.isDisabled())
    }

    /// Wiring only: the decision itself is covered in `AppPickerStartStateTests`.
    ///
    /// Asserts the explanation rather than `isDisabled()` on purpose. Nothing is
    /// selected here, so the button is disabled either way and that assertion
    /// would pass even with the state unwired: measured, it does. The text is the
    /// one signal that only appears when `startWouldBeRefused` actually
    /// reaches the view. `allowsStart` is covered as a value one layer down, and
    /// the loss itself is prevented by the guard in `WatchingController`, not
    /// here, so an unpinned `.disabled` costs a bad press and not a recording.
    func testStartButtonExplainsARefusedStart() throws {
        let sut = AppPickerView(
            state: makeState(testApps),
            startWouldBeRefused: true,
            onStartRecording: { _, _, _ in },
            onCancel: {},
        )
        let body = try sut.inspect()
        XCTAssertNoThrow(
            try body.find(text: "Another recording is already starting or under way. The menu bar shows it once it is running."),
        )
    }

    func testCancelButtonExists() throws {
        let sut = AppPickerView(
            state: makeState(testApps),
            startWouldBeRefused: false,
            onStartRecording: { _, _, _ in },
            onCancel: {},
        )
        let body = try sut.inspect()
        XCTAssertNoThrow(try body.find(button: "Cancel"))
    }

    func testCancelCallsCallback() throws {
        var called = false
        let sut = AppPickerView(
            state: makeState(testApps),
            startWouldBeRefused: false,
            onStartRecording: { _, _, _ in },
            onCancel: { called = true },
        )
        let body = try sut.inspect()
        try body.find(button: "Cancel").tap()
        XCTAssertTrue(called)
    }

    // MARK: - Header

    func testHeaderShown() throws {
        let sut = AppPickerView(
            state: makeState(testApps),
            startWouldBeRefused: false,
            onStartRecording: { _, _, _ in },
            onCancel: {},
        )
        let body = try sut.inspect()
        XCTAssertNoThrow(try body.find(text: "Record App"))
    }

    // MARK: - Meeting Title TextField

    func testMeetingTitlePlaceholderExists() throws {
        let sut = AppPickerView(
            state: makeState(testApps),
            startWouldBeRefused: false,
            onStartRecording: { _, _, _ in },
            onCancel: {},
        )
        let field = try sut.inspect().find(ViewType.TextField.self)
        XCTAssertEqual(try field.labelView().text().string(), "Meeting title (optional)")
        // Outside a `Form` that is no name for VoiceOver.
        XCTAssertEqual(try field.accessibilityLabel().string(), "Meeting title")
    }

    // MARK: - Refresh button

    func testRefreshButtonExists() throws {
        let sut = AppPickerView(
            state: makeState(testApps),
            startWouldBeRefused: false,
            onStartRecording: { _, _, _ in },
            onCancel: {},
        )
        let body = try sut.inspect()
        let images = body.findAll(ViewType.Image.self)
        let hasRefreshIcon = images.contains { (try? $0.actualImage().name()) == "arrow.clockwise" }
        XCTAssertTrue(hasRefreshIcon, "Refresh button should exist in header")
    }

    // MARK: - Empty State

    func testEmptyAppListStillShowsButtons() throws {
        let sut = AppPickerView(
            state: makeState([]),
            startWouldBeRefused: false,
            onStartRecording: { _, _, _ in },
            onCancel: {},
        )
        let body = try sut.inspect()
        XCTAssertNoThrow(try body.find(button: "Start Recording"))
        XCTAssertNoThrow(try body.find(button: "Cancel"))
    }

    // MARK: - Freshness

    @MainActor
    private final class MutableAppsProvider: RunningAppsProvider {
        var apps: [RunningApp]
        private(set) var reads = 0
        init(_ apps: [RunningApp]) { self.apps = apps }
        func runningApps() -> [RunningApp] {
            reads += 1
            return apps
        }
    }

    private func makePicker(
        _ state: AppPickerState,
        onStartRecording: @escaping (pid_t, String, String) -> Void = { _, _, _ in },
    ) -> AppPickerView {
        AppPickerView(
            state: state,
            startWouldBeRefused: false,
            onStartRecording: onStartRecording,
        ) {}
    }

    private func triggerAppear(_ sut: AppPickerView) throws {
        try sut.inspect().find(ViewType.VStack.self).callOnAppear()
    }

    func testAppearAndRefreshEachUpdateListAndReconcileSelection() throws {
        let provider = MutableAppsProvider(testApps)
        let state = AppPickerState(appsProvider: provider)
        let sut = makePicker(state)

        try triggerAppear(sut)
        XCTAssertEqual(provider.reads, 1)
        XCTAssertEqual(state.apps, testApps)

        state.selectedApp = testApps[0]
        let freshChrome = RunningApp(id: 100, name: "Chrome", bundleIdentifier: "com.google.Chrome", icon: NSImage())
        provider.apps = [freshChrome, testApps[1]]

        try sut.inspect().find(button: "Refresh").tap()
        XCTAssertEqual(provider.reads, 2)
        XCTAssertEqual(state.apps, [freshChrome, testApps[1]])
        XCTAssertEqual(state.selectedApp, freshChrome, "Refresh must keep List selection pointing at the fresh instance")

        let relaunched = RunningApp(id: 300, name: "Chrome", bundleIdentifier: "com.google.Chrome", icon: nil)
        provider.apps = [relaunched, testApps[1]]

        try sut.inspect().find(button: "Refresh").tap()
        XCTAssertEqual(provider.reads, 3)
        XCTAssertEqual(state.apps, [relaunched, testApps[1]])
        XCTAssertNil(state.selectedApp, "Refresh must drop a process that exited even if another copy with a new PID is running")
    }

    func testWorkspaceNotificationsSubscribeToWorkspaceCenterAndRefreshState() throws {
        let provider = MutableAppsProvider(testApps)
        let state = AppPickerState(appsProvider: provider)
        let sut = makePicker(state)
        try triggerAppear(sut)
        state.selectedApp = testApps[0]

        let subscriptions = workspaceSubscriptions(of: sut)
        XCTAssertEqual(
            Set(subscriptions.keys),
            [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification],
            "both workspace notifications must refresh the picker without a press",
        )
        for (name, sub) in subscriptions {
            XCTAssertIdentical(
                sub.center,
                NSWorkspace.shared.notificationCenter,
                "\(name.rawValue) must subscribe to NSWorkspace.shared.notificationCenter",
            )
        }

        // Terminate removes the exited app and clears the selection.
        provider.apps = [testApps[1]]
        subscriptions[NSWorkspace.didTerminateApplicationNotification]?.action(
            Notification(name: NSWorkspace.didTerminateApplicationNotification),
        )
        XCTAssertEqual(state.apps, [testApps[1]])
        XCTAssertNil(state.selectedApp)

        // Launch adds the newly started app without resurrecting the old selection.
        let relaunched = RunningApp(id: 300, name: "Chrome", bundleIdentifier: "com.google.Chrome", icon: nil)
        provider.apps = [relaunched, testApps[1]]
        subscriptions[NSWorkspace.didLaunchApplicationNotification]?.action(
            Notification(name: NSWorkspace.didLaunchApplicationNotification),
        )
        XCTAssertEqual(state.apps, [relaunched, testApps[1]])
        XCTAssertNil(state.selectedApp)
    }

    /// `.onReceive` compiles to a `SubscriptionView` that subscribes only when
    /// rendered, and ViewInspector mirrors the view tree instead of rendering
    /// it, so posting to the centre reaches nothing. The test walks the body
    /// for those subscriptions and returns both the centre and the action so
    /// the test verifies the right centre is observed and drives each handler.
    private func workspaceSubscriptions(
        of view: AppPickerView,
    ) -> [Notification.Name: (center: NotificationCenter, action: (Notification) -> Void)] {
        var found: [Notification.Name: (center: NotificationCenter, action: (Notification) -> Void)] = [:]
        func walk(_ value: Any) {
            let mirror = Mirror(reflecting: value)
            var action: ((Notification) -> Void)?
            var name: Notification.Name?
            var center: NotificationCenter?
            for child in mirror.children {
                switch child.label {
                case "action":
                    action = child.value as? (Notification) -> Void

                case "publisher":
                    for pub in Mirror(reflecting: child.value).children {
                        if pub.label == "name" {
                            name = pub.value as? Notification.Name
                        } else if pub.label == "center" {
                            center = pub.value as? NotificationCenter
                        }
                    }

                case "content":
                    walk(child.value)

                default:
                    break
                }
            }
            if let action, let name, let center {
                found[name] = (center: center, action: action)
            }
        }
        walk(view.body)
        return found
    }

    func testStartRecordsStillRunningApp() throws {
        let provider = MutableAppsProvider(testApps)
        let state = AppPickerState(appsProvider: provider)
        state.refresh()
        state.selectedApp = testApps[0]

        var started: (pid_t, String)?
        let sut = makePicker(state) { pid, name, _ in started = (pid, name) }

        let start = try sut.inspect().find(button: "Start Recording")
        XCTAssertFalse(start.isDisabled())
        try start.tap()
        XCTAssertEqual(started?.0, 100)
        XCTAssertEqual(started?.1, "Chrome")
        XCTAssertFalse(state.selectedAppUnavailable)
    }

    func testStartDoesNotRecordAndExplainsWhenSelectedAppExitedBeforeClick() throws {
        let provider = MutableAppsProvider(testApps)
        let state = AppPickerState(appsProvider: provider)
        state.refresh()
        state.selectedApp = testApps[0]

        // Selected app exits right before Start is pressed, before any notification arrives.
        provider.apps = [testApps[1]]

        var started = false
        let sut = makePicker(state) { _, _, _ in started = true }

        try sut.inspect().find(button: "Start Recording").tap()
        XCTAssertFalse(started, "a dead PID must not reach the recorder")
        XCTAssertNil(state.selectedApp)
        XCTAssertEqual(state.apps, [testApps[1]])
        XCTAssertTrue(state.selectedAppUnavailable)
        XCTAssertNoThrow(
            try sut.inspect().find(text: "That app is no longer available. Choose another one."),
            "the picker must say why Start did not start",
        )

        // A late workspace terminate notification arriving right after must not wipe the explanation.
        state.refresh()
        XCTAssertTrue(state.selectedAppUnavailable)
        XCTAssertNoThrow(
            try sut.inspect().find(text: "That app is no longer available. Choose another one."),
        )

        // Choosing another app clears the explanation and re-enables Start.
        state.selectedApp = testApps[1]
        XCTAssertFalse(state.selectedAppUnavailable)
        XCTAssertThrowsError(
            try sut.inspect().find(text: "That app is no longer available. Choose another one."),
        )
    }

    func testStartDoesNotRecordAndExplainsWhenSelectedAppRelaunchedUnderNewPID() throws {
        let provider = MutableAppsProvider(testApps)
        let state = AppPickerState(appsProvider: provider)
        state.refresh()
        state.selectedApp = testApps[0]

        let relaunched = RunningApp(id: 300, name: "Chrome", bundleIdentifier: "com.google.Chrome", icon: nil)
        provider.apps = [relaunched, testApps[1]]

        var started = false
        let sut = makePicker(state) { _, _, _ in started = true }

        try sut.inspect().find(button: "Start Recording").tap()
        XCTAssertFalse(started, "a dead PID must not reach the recorder, and a new PID must be chosen explicitly")
        XCTAssertNil(state.selectedApp)
        XCTAssertEqual(state.apps, [relaunched, testApps[1]])
        XCTAssertTrue(state.selectedAppUnavailable)
        XCTAssertNoThrow(
            try sut.inspect().find(text: "That app is no longer available. Choose another one."),
        )
    }

    func testStartIsDisabledWithoutExplanationOnceRefreshDropsAnExitedSelection() throws {
        let provider = MutableAppsProvider(testApps)
        let state = AppPickerState(appsProvider: provider)
        state.refresh()
        state.selectedApp = testApps[0]

        provider.apps = [testApps[1]]
        state.refresh()

        let sut = makePicker(state)
        let start = try sut.inspect().find(button: "Start Recording")
        XCTAssertTrue(start.isDisabled(), "the pruned selection leaves nothing to record")
        XCTAssertFalse(state.selectedAppUnavailable)
        XCTAssertThrowsError(
            try sut.inspect().find(text: "That app is no longer available. Choose another one."),
        )
    }
}
