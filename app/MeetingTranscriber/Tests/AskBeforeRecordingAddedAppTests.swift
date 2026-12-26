@testable import Core
@testable import Detection
@testable import MeetingTranscriber
@testable import Pipeline
import ViewInspector
import XCTest

/// "Ask before recording" for an app added with Add App…. Its name is the name
/// of its file, which can change, so the choice goes by its bundle ID, and in
/// doubt the app is asked about.
///
/// Finder stands in for an added app: it is on every Mac, and its name differs
/// from its bundle ID.
@MainActor
final class AskBeforeRecordingAddedAppTests: XCTestCase {
    private static let finderID = "com.apple.finder"

    private func toggle(of app: String, in settings: AppSettings) throws -> InspectableView<ViewType.Toggle> {
        let view = MeetingsSettingsView(settings: settings, notificationVisibility: nil)
        let row = try XCTUnwrap(settings.askFirstRows.firstIndex { $0.first?.appName == app }, "\(app) has no row")
        return try view.inspect()
            .find(viewWithAccessibilityIdentifier: A11yID.askBeforeRecordingToggle(row))
            .find(ViewType.Toggle.self)
    }

    private func meeting(in app: AppMeetingPattern) -> DetectedMeeting {
        DetectedMeeting(pattern: app, windowTitle: "Call", ownerName: app.appName, windowPID: 100)
    }

    // MARK: - The setting

    func testTheSwitchStoresTheBundleIDAndShowsTheName() throws {
        let settings = try makeIsolatedSettings()
        settings.watchCustomApps = [Self.finderID]

        try toggle(of: "Finder", in: settings).tap()
        XCTAssertEqual(settings.askBeforeRecordingApps, [Self.finderID])
        XCTAssertTrue(try toggle(of: "Finder", in: settings).isOn())

        try toggle(of: "Finder", in: settings).tap()
        XCTAssertEqual(settings.askBeforeRecordingApps, [])
    }

    func testTheChoiceHoldsWhicheverWayABuiltInAppIsWatched() throws {
        let settings = try makeIsolatedSettings()
        settings.watchCustomApps = [AskFirstRig.whatsAppID]
        let added = MicInputDetector.meetingPattern(ofAddedApp: AskFirstRig.whatsAppID)

        try toggle(of: added.appName, in: settings).tap()
        XCTAssertEqual(settings.askBeforeRecordingApps, ["WhatsApp"], "whatever the file is called")
        settings.watchWhatsApp = true

        XCTAssertTrue(ConsentDenyListStore(settings: settings).asksFirst(.whatsApp))
        XCTAssertTrue(try toggle(of: "WhatsApp", in: settings).isOn())
    }

    /// Teams by its built-in switch and an added app of that name share a row.
    /// The name is only the added one's file name of today.
    func testARowOfTwoAppsKeepsAskingAboutTheAddedOneOnceItIsRenamed() throws {
        let settings = try makeIsolatedSettings()
        func added(named name: String) -> AppMeetingPattern {
            AppMeetingPattern(appName: name, ownerNames: [], meetingPatterns: [], identity: "com.example.teams")
        }
        let rows = AppSettings.askFirstRows(of: [.teams, .slack, added(named: "Microsoft Teams")])
        XCTAssertEqual(rows.map { $0.map(\.identity) }, [["Microsoft Teams", "com.example.teams"], ["Slack"]])

        let row = try XCTUnwrap(rows.first)
        settings.setAsksFirst(true, for: row)
        XCTAssertTrue(settings.asksFirst(row))
        XCTAssertTrue(ConsentDenyListStore(settings: settings).asksFirst(added(named: "Teams Classic")))

        settings.askBeforeRecordingApps = ["com.example.teams"]
        XCTAssertFalse(settings.asksFirst([.slack, added(named: "Microsoft Teams")]), "on only when both ask")
        settings.setAsksFirst(false, for: row)
        XCTAssertEqual(settings.askBeforeRecordingApps, [])
    }

    func testAnAppAddedNextToOneOfItsNameThatAsksGetsItsOwnEntry() throws {
        let settings = try makeIsolatedSettings()
        settings.askBeforeRecordingApps = ["Finder"]
        let view = MeetingsSettingsView(settings: settings, notificationVisibility: nil)

        view.addWatchedApps(at: [URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app")])
        XCTAssertEqual(settings.askBeforeRecordingApps, ["Finder", Self.finderID])
    }

    func testRemovingAnAddedAppRemovesItsEntry() throws {
        let settings = try makeIsolatedSettings()
        settings.watchCustomApps = [Self.finderID, AskFirstRig.whatsAppID]
        settings.watchWhatsApp = true
        settings.askBeforeRecordingApps = [Self.finderID, "WhatsApp"]
        func remove(_ index: Int) throws {
            try MeetingsSettingsView(settings: settings, notificationVisibility: nil).inspect()
                .find(viewWithAccessibilityIdentifier: A11yID.watchCustomAppRemove(index)).button().tap()
        }

        try remove(1)
        XCTAssertEqual(settings.askBeforeRecordingApps, [Self.finderID, "WhatsApp"], "the built-in is still watched")
        try remove(0)
        XCTAssertEqual(settings.askBeforeRecordingApps, ["WhatsApp"])
    }

    func testAnEntryStaysWhileAnotherAddedAppSharesIt() throws {
        let settings = try makeIsolatedSettings()
        settings.watchCustomApps = Array(CallAudioProcess.faceTimeMicOwners.prefix(2))
        settings.askBeforeRecordingApps = ["FaceTime"]
        XCTAssertEqual(settings.watchCustomApps.count, 2)

        settings.unwatchAddedApp(CallAudioProcess.faceTimeMicOwners[0])
        XCTAssertEqual(settings.askBeforeRecordingApps, ["FaceTime"])
        settings.unwatchAddedApp(CallAudioProcess.faceTimeMicOwners[1])
        XCTAssertEqual(settings.askBeforeRecordingApps, [])
    }

    func testAnEntryCoversTheSameAppKnownByNameButNoOtherAddedApp() throws {
        let settings = try makeIsolatedSettings()
        settings.askBeforeRecordingApps = [Self.finderID]
        let store = ConsentDenyListStore(settings: settings)
        func finder(identity: String?) -> AppMeetingPattern {
            AppMeetingPattern(appName: "Finder", ownerNames: [], meetingPatterns: [], identity: identity)
        }

        XCTAssertTrue(store.asksFirst(finder(identity: nil)), "found by another channel, by name")
        XCTAssertFalse(store.asksFirst(finder(identity: "com.example.finder")))
    }

    func testTheRowIsNamedAsUnderAppsToWatch() {
        XCTAssertEqual(AppMeetingPattern.faceTime.nameInSettings, "FaceTime and Phone")
        XCTAssertEqual(AppMeetingPattern.slack.nameInSettings, "Slack")
    }

    // MARK: - Detection and the question

    /// Stored under the ID, detected under the ID: the name the app has when
    /// watching starts plays no part.
    func testAnAddedAppIsAskedAboutByItsBundleID() async throws {
        let rig = AskFirstRig()
        let loop = try makeAskFirstLoop(rig, watching: [], askingFirst: [Self.finderID], addedApps: [Self.finderID])
        rig.microphone = [Self.finderID]
        loop.start()
        defer { loop.stop() }

        await waitUntil(rig.prompt.count == 1)
        XCTAssertEqual(rig.prompt.bodies, ["A call is active in Finder."])
        await rig.waitForPolls(5)
        XCTAssertEqual(rig.recorded, [])

        rig.prompt.answer(.granted)
        await waitUntil(rig.recorded == ["Finder"])
        XCTAssertEqual(rig.recorded, ["Finder"])
    }

    func testTheNarrowerOfTwoAddedAppsClaimsItsProcess() async throws {
        let rig = AskFirstRig()
        let loop = try makeAskFirstLoop(
            rig, watching: [], askingFirst: ["com.example.app.calls"], addedApps: ["com.example.app", "com.example.app.calls"],
        )
        rig.microphone = ["com.example.app.calls"]
        loop.start()
        defer { loop.stop() }

        await waitUntil(rig.prompt.count == 1)
        XCTAssertEqual(rig.prompt.count, 1)
        XCTAssertEqual(rig.recorded, [])
    }

    func testHoldingBackOneAddedAppLeavesAnotherOfTheSameNameAlone() {
        func pattern(_ bundleID: String) -> MicInputDetector.MicPattern {
            .init(appName: "Calls", bundleIDs: [bundleID], usesBuiltInMeetingPattern: false, identity: bundleID)
        }
        let detector = MicInputDetector(patterns: [pattern("com.example.a"), pattern("com.example.b")], confirmationCount: 1)
        detector.windowListProvider = { [] }
        detector.processProvider = {
            [
                .init(bundleID: "com.example.a", pid: 100, isRunningInput: true),
                .init(bundleID: "com.example.b", pid: 101, isRunningInput: true),
            ]
        }

        detector.holdBack { $0.identity == "com.example.a" }
        XCTAssertEqual(detector.checkOnce()?.pattern.identity, "com.example.b")
    }

    /// Both calls were found before both apps were turned off, so each is
    /// judged by the patterns it was found with.
    func testTurningOffTwoAddedAppsOfTheSameNameKeepsBothCallsGoing() throws {
        func pattern(_ bundleID: String) -> MicInputDetector.MicPattern {
            .init(appName: "Calls", bundleIDs: [bundleID], usesBuiltInMeetingPattern: false, identity: bundleID)
        }
        var watched = [pattern("com.example.a"), pattern("com.example.b")]
        let detector = MicInputDetector(patterns: { watched }, confirmationCount: 1)
        detector.windowListProvider = { [] }
        detector.processProvider = {
            [
                .init(bundleID: "com.example.a", pid: 100, isRunningInput: true),
                .init(bundleID: "com.example.b", pid: 101, isRunningInput: true),
            ]
        }
        let first = try XCTUnwrap(detector.checkOnce())
        detector.holdBack { $0 == first.pattern }
        let second = try XCTUnwrap(detector.checkOnce())
        XCTAssertNotEqual(first.pattern.identity, second.pattern.identity)

        watched = []
        XCTAssertNil(detector.checkOnce())
        XCTAssertTrue(detector.isMeetingActive(first))
        XCTAssertTrue(detector.isMeetingActive(second))
    }

    /// Teams added by hand next to the built-in Teams: one call, found by both
    /// channels, must not be recorded through the one the user did not answer.
    func testANoCoversTheSameAppFoundByAnotherChannel() throws {
        let rig = AskFirstRig()
        let loop = try makeAskFirstLoop(rig, watching: [\.watchTeams], askingFirst: [])
        let added = AppMeetingPattern(
            appName: "Microsoft Teams", ownerNames: [], meetingPatterns: [], identity: "com.example.teams",
        )
        rig.assertions = AskFirstRig.teamsCall(id: 1)
        loop.followCall(of: meeting(in: added))
        loop.keepUnrecorded(meeting(in: added), answer: .declined)

        XCTAssertFalse(loop.recordsWithoutAsking(meeting(in: .teams)))
        let other = AppMeetingPattern(
            appName: "Microsoft Teams", ownerNames: [], meetingPatterns: [], identity: "com.example.other",
        )
        XCTAssertTrue(loop.recordsWithoutAsking(meeting(in: other)), "another added app is another app")
    }
}
