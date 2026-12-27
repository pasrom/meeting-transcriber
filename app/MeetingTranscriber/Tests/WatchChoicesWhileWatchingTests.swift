@testable import Core
@testable import Detection
@testable import MeetingTranscriber
@testable import Pipeline
import XCTest

/// "Apps to Watch" changed while watching runs. Every test takes the detectors
/// production builds from the settings and changes the settings afterwards, so
/// a choice read only when they are built turns them red.
@MainActor
final class WatchChoicesWhileWatchingTests: XCTestCase {
    // MARK: - Turned off before the call is confirmed

    func testAnAppTurnedOffAfterItsFirstSightingIsNotDetected() throws {
        let rig = try makeWatchChoicesRig()
        rig.assertions.assertionProvider = { WatchChoicesRig.teamsCall }

        XCTAssertNil(rig.assertions.checkOnce(), "one sighting confirms nothing")
        rig.settings.watchTeams = false

        XCTAssertNil(confirm(rig.assertions))
    }

    func testAMicrophoneAppTurnedOffAfterItsFirstSightingIsNotDetected() throws {
        let rig = try makeWatchChoicesRig { $0.watchWhatsApp = true }
        rig.mic.processProvider = holdingTheMic("net.whatsapp.WhatsApp")

        XCTAssertNil(rig.mic.checkOnce(), "one sighting confirms nothing")
        rig.settings.watchWhatsApp = false

        XCTAssertNil(confirm(rig.mic))
    }

    func testAnAddedAppRemovedAfterItsFirstSightingIsNotDetected() throws {
        let rig = try makeWatchChoicesRig { $0.watchCustomApps = [WatchChoicesRig.customApp] }
        rig.mic.processProvider = holdingTheMic(WatchChoicesRig.customApp)

        XCTAssertNil(rig.mic.checkOnce(), "one sighting confirms nothing")
        rig.settings.watchCustomApps = []

        XCTAssertNil(confirm(rig.mic))
    }

    func testABrowserCallIsNotDetectedOnceBrowserMeetingsAreOff() throws {
        let rig = try makeWatchChoicesRig { $0.watchBrowserMeetings = true }
        rig.assertions.assertionProvider = { WatchChoicesRig.chromeCall }

        XCTAssertNil(rig.assertions.checkOnce(), "one sighting confirms nothing")
        rig.settings.watchBrowserMeetings = false

        XCTAssertNil(confirm(rig.assertions))
    }

    // MARK: - Turned on

    func testAnAppTurnedOnIsDetected() throws {
        let rig = try makeWatchChoicesRig { $0.watchZoom = false }
        rig.assertions.assertionProvider = { WatchChoicesRig.zoomCall }
        XCTAssertNil(confirm(rig.assertions))

        rig.settings.watchZoom = true

        XCTAssertNil(rig.assertions.checkOnce(), "the polls before it was turned on must not count")
        XCTAssertEqual(rig.assertions.checkOnce()?.pattern.appName, "Zoom")
    }

    func testAMicrophoneAppTurnedOnIsDetected() throws {
        let rig = try makeWatchChoicesRig()
        rig.mic.processProvider = holdingTheMic("net.whatsapp.WhatsApp", WatchChoicesRig.customApp)
        XCTAssertNil(confirm(rig.mic))

        rig.settings.watchWhatsApp = true
        XCTAssertEqual(confirm(rig.mic)?.pattern.appName, "WhatsApp")

        rig.settings.watchWhatsApp = false
        rig.settings.watchCustomApps = [WatchChoicesRig.customApp]
        XCTAssertEqual(confirm(rig.mic)?.pattern.appName, WatchChoicesRig.customApp)
    }

    /// With its last app off the microphone channel skips its whole round. The
    /// sighting from before must not wait there and confirm a later call alone.
    func testASightingFromBeforeTheLastMicrophoneAppWasTurnedOffDoesNotCount() throws {
        let rig = try makeWatchChoicesRig { $0.watchWhatsApp = true }
        rig.mic.processProvider = holdingTheMic("net.whatsapp.WhatsApp")
        XCTAssertNil(rig.mic.checkOnce())

        rig.settings.watchWhatsApp = false
        XCTAssertNil(rig.mic.checkOnce())
        rig.settings.watchWhatsApp = true

        XCTAssertNil(rig.mic.checkOnce(), "one sighting since it was turned on confirms nothing")
        XCTAssertNotNil(rig.mic.checkOnce())
    }

    /// An added app goes by the name macOS gives for it. Looking that up anew
    /// on every poll could rename a call in the middle of its confirmation.
    func testMicrophonePatternsAreBuiltAgainOnlyWhenTheChoiceChanges() throws {
        let settings = try makeWatchChoicesRig().settings
        var builds: [[String]] = []
        let patterns = WatchingController.micPatterns(settings: settings) { apps, added in
            builds.append(added)
            return MicInputDetector.patterns(watching: apps, customBundleIDs: added)
        }

        _ = patterns()
        _ = patterns()
        XCTAssertEqual(builds, [[]])

        settings.watchCustomApps = [WatchChoicesRig.customApp]
        XCTAssertEqual(patterns().map(\.appName), [WatchChoicesRig.customApp])
        settings.watchSlack = true
        XCTAssertEqual(patterns().map(\.appName), ["Slack", WatchChoicesRig.customApp])
        XCTAssertEqual(builds.count, 3)
    }

    // MARK: - Other apps

    func testTurningAnAppOffKeepsTheSightingsOfTheOthers() throws {
        let rig = try makeWatchChoicesRig { settings in
            settings.watchWhatsApp = true
            settings.watchWeChat = true
        }
        rig.assertions.assertionProvider = { WatchChoicesRig.teamsCall.merging(WatchChoicesRig.zoomCall) { first, _ in first } }
        rig.mic.processProvider = holdingTheMic("net.whatsapp.WhatsApp", "com.tencent.xinWeChat")
        XCTAssertNil(rig.assertions.checkOnce())
        XCTAssertNil(rig.mic.checkOnce())

        rig.settings.watchTeams = false
        rig.settings.watchWeChat = false

        XCTAssertEqual(rig.assertions.checkOnce()?.pattern.appName, "Zoom")
        XCTAssertEqual(rig.mic.checkOnce()?.pattern.appName, "WhatsApp")
    }

    /// Off and on again is no way around the pause after a recording, which
    /// keeps the call just recorded from starting another one.
    func testTheCooldownOutlivesTurningTheAppOffAndOn() throws {
        let rig = try makeWatchChoicesRig()
        rig.assertions.assertionProvider = { WatchChoicesRig.teamsCall }
        rig.assertions.reset(appName: "Microsoft Teams")

        rig.settings.watchTeams = false
        XCTAssertNil(rig.assertions.checkOnce())
        rig.settings.watchTeams = true

        XCTAssertNil(confirm(rig.assertions))
    }

    // MARK: - Turned off while its meeting is recorded or asked about

    func testAMeetingAlreadyFoundStaysActiveWhenItsAppIsTurnedOff() throws {
        let rig = try makeWatchChoicesRig { $0.watchBrowserMeetings = true }
        for (call, turnOff) in [
            (WatchChoicesRig.teamsCall, \AppSettings.watchTeams),
            (WatchChoicesRig.zoomCall, \AppSettings.watchZoom),
            (WatchChoicesRig.chromeCall, \AppSettings.watchBrowserMeetings),
        ] {
            rig.assertions.assertionProvider = { call }
            let meeting = try XCTUnwrap(confirm(rig.assertions))

            rig.settings[keyPath: turnOff] = false

            XCTAssertNil(rig.assertions.checkOnce(), "\(meeting.ownerName) must not be found again")
            XCTAssertTrue(rig.assertions.isMeetingActive(meeting), meeting.ownerName)
            rig.assertions.assertionProvider = { [:] }
            XCTAssertFalse(rig.assertions.isMeetingActive(meeting), "\(meeting.ownerName) must still end")
        }
    }

    func testAMicrophoneMeetingAlreadyFoundStaysActiveWhenItsAppIsTurnedOff() throws {
        let rig = try makeWatchChoicesRig { settings in
            settings.watchSlack = true
            settings.watchCustomApps = [WatchChoicesRig.customApp]
        }
        for (helper, turnOff) in [
            ("com.tinyspeck.slackmacgap.helper", { $0.watchSlack = false }),
            ("\(WatchChoicesRig.customApp).helper", { $0.watchCustomApps = [] }),
        ] as [(String, (AppSettings) -> Void)] {
            rig.mic.processProvider = holdingTheMic(helper)
            let meeting = try XCTUnwrap(confirm(rig.mic))

            turnOff(rig.settings)

            XCTAssertNil(rig.mic.checkOnce(), "\(helper) must not be found again")
            XCTAssertTrue(rig.mic.isMeetingActive(meeting), helper)
            rig.mic.processProvider = { [] }
            XCTAssertFalse(rig.mic.isMeetingActive(meeting), "\(helper) must still end")
        }
    }

    /// The set a meeting was found with is about that meeting only. An app
    /// that was removed must not vouch for one of the same name that another
    /// detector found.
    func testARemovedAppDoesNotVouchForAnotherMeetingOfItsName() throws {
        let rig = try makeWatchChoicesRig { $0.watchCustomApps = [WatchChoicesRig.customApp] }
        rig.mic.processProvider = holdingTheMic(WatchChoicesRig.customApp)
        let meeting = try XCTUnwrap(confirm(rig.mic))
        rig.settings.watchCustomApps = []
        let namesake = DetectedMeeting(
            pattern: AppMeetingPattern(
                appName: meeting.pattern.appName, ownerNames: meeting.pattern.ownerNames, meetingPatterns: [],
                requiresRecordingConsent: true,
            ),
            windowTitle: "Call", ownerName: meeting.ownerName, windowPID: 60,
        )

        XCTAssertTrue(rig.mic.isMeetingActive(meeting))
        XCTAssertFalse(rig.mic.isMeetingActive(namesake))
    }

    /// A muted call that outlasts the maximum duration keeps its mute for the
    /// next recording as long as it is live, also while its app is off:
    /// turned on again during the call, it must not record an open microphone.
    func testAMuteOutlivesTurningTheAppOffWhileItsCallGoesOn() async throws {
        let clock = TestClock()
        let start = clock.now
        let rig = try makeWatchChoicesRig()
        rig.assertions.assertionProvider = {
            clock.now.timeIntervalSince(start) < 3 ? WatchChoicesRig.teamsCall : [:]
        }
        let recorder = makeMockRecorder()
        recorder.canMuteMic = true
        var loop: WatchLoop?
        defer { loop = nil }
        var carried: [Bool] = []
        var carriedAfterTheCall: [Bool] = []
        loop = WatchLoop(
            detector: rig.composite, recorderFactory: { recorder },
            pollInterval: 0.05, endGracePeriod: 0.5, maxDuration: 1,
            nowProvider: { clock.now },
            sleepProvider: { interval in
                loop?.setMicMuted(true)
                if loop?.state == .recording { rig.settings.watchTeams = false }
                await clock.sleep(for: interval)
                let elapsed = clock.now.timeIntervalSince(start)
                guard recorder.stopCalled, loop?.state == .watching else { return }
                if elapsed < 2.9 { carried.append(loop?.mutedCallToContinue != nil) }
                if elapsed > 3.2 { carriedAfterTheCall.append(loop?.mutedCallToContinue != nil) }
            },
        )
        loop?.permissionChecker = { .allHealthy }

        loop?.start()
        await waitFor(clock.now.timeIntervalSince(start) > 4, timeout: .seconds(10))
        loop?.stop()

        XCTAssertFalse(carried.isEmpty)
        XCTAssertFalse(carried.contains(false))
        XCTAssertFalse(carriedAfterTheCall.isEmpty)
        XCTAssertFalse(carriedAfterTheCall.contains(true), "the mute ends with its call")
    }

    /// "Record" is the user's later and more specific word than the toggle.
    func testRecordAnsweredAfterBrowserMeetingsWereTurnedOffRecordsThatCall() async throws {
        let rig = try makeWatchChoicesRig { $0.watchBrowserMeetings = true }
        rig.assertions.assertionProvider = { WatchChoicesRig.chromeCall }
        let prompt = OpenPrompt()
        let recorder = makeMockRecorder()
        let clock = TestClock()
        let loop = WatchLoop(
            detector: rig.composite, recorderFactory: { recorder },
            pollInterval: 0.05, endGracePeriod: 0.5, notifier: prompt,
            nowProvider: { clock.now }, sleepProvider: { await clock.sleep(for: $0) },
        )
        loop.permissionChecker = { .allHealthy }
        loop.start()
        defer { loop.stop() }
        await waitFor(prompt.isOpen, timeout: .seconds(10))
        XCTAssertTrue(prompt.isOpen)

        rig.settings.watchBrowserMeetings = false
        let turnedOff = clock.now
        await waitFor(clock.now.timeIntervalSince(turnedOff) > 0.5, timeout: .seconds(10))
        XCTAssertFalse(recorder.startCalled, "nothing may be recorded before the answer")
        XCTAssertTrue(loop.answerParkedConsent(granted: true))

        await waitFor(recorder.startCalled, timeout: .seconds(10))
        XCTAssertTrue(recorder.startCalled)
    }

    // MARK: - Safari and Firefox

    func testFirefoxFollowsTheBrowserMeetingsToggleAndTheDenyList() throws {
        let rig = try makeWatchChoicesRig()
        rig.mic.processProvider = holdingTheMic("org.mozilla.firefox")
        XCTAssertNil(confirm(rig.mic))

        rig.settings.watchBrowserMeetings = true
        let meeting = try XCTUnwrap(confirm(rig.mic))
        XCTAssertEqual(meeting.pattern.appName, "Firefox")
        XCTAssertTrue(meeting.pattern.requiresRecordingConsent)

        ConsentDenyListStore(settings: rig.settings).deny(meeting.pattern.appName)
        XCTAssertNil(confirm(rig.mic), "\"Never for this app\" must end the question")
    }

    #if !APPSTORE
        func testSafariFollowsTheBrowserMeetingsToggle() throws {
            let rig = try makeWatchChoicesRig()
            rig.mic.processProvider = holdingTheMic("com.apple.WebKit.GPU")
            XCTAssertNil(confirm(rig.mic))

            rig.settings.watchBrowserMeetings = true
            let meeting = try XCTUnwrap(confirm(rig.mic))
            XCTAssertEqual(meeting.pattern.appName, "Safari")
            XCTAssertTrue(meeting.pattern.requiresRecordingConsent)

            rig.settings.watchBrowserMeetings = false
            XCTAssertNil(confirm(rig.mic))
            XCTAssertTrue(rig.mic.isMeetingActive(meeting))
        }
    #endif
}
