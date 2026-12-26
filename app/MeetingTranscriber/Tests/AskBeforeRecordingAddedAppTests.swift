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

    private func picker(_ identifier: String, _ settings: AppSettings) throws -> InspectableView<ViewType.Picker> {
        try MeetingsSettingsView(settings: settings, notificationVisibility: nil).inspect()
            .find(viewWithAccessibilityIdentifier: identifier)
            .find(ViewType.Picker.self)
    }

    private func remove(_ index: Int, _ settings: AppSettings) throws {
        try MeetingsSettingsView(settings: settings, notificationVisibility: nil).inspect()
            .find(viewWithAccessibilityIdentifier: A11yID.watchCustomAppRemove(index)).button().tap()
    }

    private func meeting(in app: AppMeetingPattern) -> DetectedMeeting {
        DetectedMeeting(pattern: app, windowTitle: "Call", ownerName: app.appName, windowPID: 100)
    }

    // MARK: - The setting

    func testTheChoiceIsStoredByBundleIDAndShownByName() throws {
        let settings = try makeIsolatedSettings()
        settings.watchCustomApps = [Self.finderID]
        let choice = A11yID.watchCustomAppChoice(0)
        XCTAssertEqual(try picker(choice, settings).labelView().text().string(), "Finder")
        XCTAssertEqual(try picker(choice, settings).selectedValue(WatchChoice.self), WatchChoice.automatic)

        try picker(choice, settings).select(value: WatchChoice.askFirst)
        XCTAssertEqual(settings.askBeforeRecordingApps, [Self.finderID])
        XCTAssertEqual(try picker(choice, settings).selectedValue(WatchChoice.self), WatchChoice.askFirst)

        try picker(choice, settings).select(value: WatchChoice.automatic)
        XCTAssertEqual(settings.askBeforeRecordingApps, [])
        XCTAssertEqual(settings.watchCustomApps, [Self.finderID])
    }

    /// Off keeps the row and takes the app from the list detection reads.
    func testAnAddedAppSetToOffStaysListedAndIsNotWatched() throws {
        let settings = try makeIsolatedSettings()
        settings.watchCustomApps = [Self.finderID, "com.example.zz"]
        let choice = A11yID.watchCustomAppChoice(1)

        try picker(choice, settings).select(value: WatchChoice.off)
        XCTAssertEqual(settings.watchCustomApps, ["com.example.zz"])
        XCTAssertEqual(settings.watchCustomAppsOff, [Self.finderID])
        XCTAssertEqual(try picker(choice, settings).selectedValue(WatchChoice.self), WatchChoice.off, "in the place it had")

        try picker(choice, settings).select(value: WatchChoice.askFirst)
        XCTAssertEqual(settings.watchCustomApps, ["com.example.zz", Self.finderID])
        XCTAssertEqual(settings.watchCustomAppsOff, [])
        XCTAssertEqual(settings.askBeforeRecordingApps, [Self.finderID])

        try picker(choice, settings).select(value: WatchChoice.off)
        try remove(1, settings)
        XCTAssertEqual(settings.watchCustomAppsOff, [])
        XCTAssertEqual(settings.askBeforeRecordingApps, [])
    }

    /// An older version knows only the watched list, so it can add an app that
    /// is off here a second time. It is watched, and that is what the row says.
    func testAnAppInBothListsIsOneWatchedRow() throws {
        let settings = try makeIsolatedSettings()
        settings.watchCustomApps = [Self.finderID]
        settings.watchCustomAppsOff = [Self.finderID]
        XCTAssertEqual(settings.addedCallApps.map(\.bundleID), [Self.finderID])
        XCTAssertEqual(settings.watchedAppRows.filter { !$0.added.isEmpty }.map(\.added.count), [1])
        let choice = A11yID.watchCustomAppChoice(0)
        XCTAssertEqual(try picker(choice, settings).selectedValue(WatchChoice.self), WatchChoice.automatic)

        try picker(choice, settings).select(value: WatchChoice.off)
        XCTAssertEqual(settings.watchCustomApps, [])
        XCTAssertEqual(settings.watchCustomAppsOff, [Self.finderID])
    }

    func testAnAppSetToOffSurvivesAReload() throws {
        let suite = "AskBeforeRecordingAddedAppTests-\(getpid())-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(DefaultsSuite.open(suite))
        addTeardownBlock { DefaultsSuite.remove(suite) }
        func load() -> AppSettings {
            AppSettings(
                defaults: defaults, apiKeyAccount: "\(suite)-openAI", claudeAPIKeyAccount: "\(suite)-claude",
                notionAPIKeyAccount: "\(suite)-notion",
            )
        }
        XCTAssertEqual(load().watchCustomAppsOff, [])
        load().watchCustomAppsOff = [Self.finderID]
        XCTAssertEqual(load().watchCustomAppsOff, [Self.finderID])
    }

    func testAddingAnAppThatIsOffWatchesItAgain() throws {
        let settings = try makeIsolatedSettings()
        settings.watchCustomAppsOff = [Self.finderID]
        MeetingsSettingsView(settings: settings, notificationVisibility: nil)
            .addWatchedApps(at: [URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app")])
        XCTAssertEqual(settings.watchCustomApps, [Self.finderID])
        XCTAssertEqual(settings.watchCustomAppsOff, [])
    }

    /// WhatsApp added by hand, from before it had a row: one app, one row, whose
    /// choice is about both.
    func testAnAddedAppThatIsABuiltInOneSharesItsRow() throws {
        let settings = try makeIsolatedSettings()
        settings.watchCustomApps = [AskFirstRig.whatsAppID]
        let choice = SettingID.watchWhatsApp.id
        XCTAssertThrowsError(try picker(A11yID.watchCustomAppChoice(0), settings), "no second row")
        XCTAssertEqual(try picker(choice, settings).selectedValue(WatchChoice.self), WatchChoice.automatic, "it is recorded, by whichever way")

        try picker(choice, settings).select(value: WatchChoice.askFirst)
        XCTAssertEqual(settings.askBeforeRecordingApps, ["WhatsApp"], "whatever the file is called")
        XCTAssertTrue(ConsentDenyListStore(settings: settings).asksFirst(.whatsApp))

        try picker(choice, settings).select(value: WatchChoice.off)
        XCTAssertFalse(settings.watchWhatsApp)
        XCTAssertEqual(settings.watchCustomApps, [])

        try remove(0, settings)
        XCTAssertEqual(settings.watchCustomAppsOff, [])
        XCTAssertNoThrow(try picker(choice, settings), "the built-in app keeps its row")
    }

    /// Teams by its built-in row and an added app of that name share a row. The
    /// name is only the added one's file name of today.
    func testARowOfTwoAppsKeepsAskingAboutTheAddedOneOnceItIsRenamed() throws {
        let settings = try makeIsolatedSettings()
        func added(named name: String) -> AddedCallApp {
            AddedCallApp(
                bundleID: "com.example.teams", name: name,
                app: AppMeetingPattern(appName: name, ownerNames: [], meetingPatterns: [], identity: "com.example.teams"),
            )
        }
        settings.watchCustomApps = ["com.example.teams"]
        let builtIn = BuiltInCallApp.all.filter { [.watchTeams, .watchSlack].contains($0.setting) }
        let rows = WatchedAppRow.rows(builtIn: builtIn, added: [added(named: "Microsoft Teams")])
        XCTAssertEqual(rows.map { $0.apps.map(\.identity) }, [["Microsoft Teams", "com.example.teams"], ["Slack"]])

        let row = try XCTUnwrap(rows.first)
        settings.setWatchChoice(.askFirst, for: row)
        XCTAssertEqual(settings.watchChoice(for: row), .askFirst)
        XCTAssertTrue(ConsentDenyListStore(settings: settings).asksFirst(added(named: "Teams Classic").app))

        settings.setWatchChoice(.automatic, for: row)
        XCTAssertEqual(settings.askBeforeRecordingApps, [])
        XCTAssertEqual(settings.watchChoice(for: row), .automatic)
    }

    func testARowSaysAskFirstOnlyWhenEveryWatchedAppOfItAsks() throws {
        let settings = try makeIsolatedSettings()
        let slack = try XCTUnwrap(BuiltInCallApp.all.first { $0.setting == .watchSlack })
        let row = WatchedAppRow(builtIn: slack, added: [AddedCallApp(bundleID: Self.finderID)])
        settings.watchCustomApps = [Self.finderID]
        settings.askBeforeRecordingApps = [Self.finderID]
        XCTAssertEqual(settings.watchChoice(for: row), .askFirst, "Slack is off and does not count")
        settings.watchSlack = true
        XCTAssertEqual(settings.watchChoice(for: row), .automatic)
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
        let row = try XCTUnwrap(settings.addedCallApps.firstIndex { $0.bundleID == AskFirstRig.whatsAppID })

        try remove(row, settings)
        XCTAssertEqual(settings.askBeforeRecordingApps, [Self.finderID, "WhatsApp"], "the built-in is still listed")
        try remove(0, settings)
        XCTAssertEqual(settings.askBeforeRecordingApps, ["WhatsApp"])
    }

    func testAnEntryStaysWhileAnotherAppOfItsRowSharesIt() throws {
        let settings = try makeIsolatedSettings()
        settings.watchCustomApps = Array(CallAudioProcess.faceTimeMicOwners.prefix(2))
        settings.askBeforeRecordingApps = ["FaceTime"]
        XCTAssertEqual(settings.watchedAppRows.first { $0.id == "FaceTime" }?.added.count, 2)

        settings.removeAddedApp(CallAudioProcess.faceTimeMicOwners[0])
        XCTAssertEqual(settings.askBeforeRecordingApps, ["FaceTime"])
        settings.removeAddedApp(CallAudioProcess.faceTimeMicOwners[1])
        XCTAssertEqual(settings.askBeforeRecordingApps, ["FaceTime"], "kept with the built-in row, as when that is turned off")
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
