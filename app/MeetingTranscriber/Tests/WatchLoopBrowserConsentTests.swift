@testable import Core
@testable import Detection
@testable import MeetingTranscriber
@testable import Pipeline
import XCTest

/// The `WatchLoop` consent gate for browser meetings (issue #503): meetings
/// whose pattern requires consent prompt before recording instead of
/// auto-starting, and a decline must not re-prompt on every poll. Driven
/// through the real `start()`/`watchLoop()` path so the gate is exercised in
/// place, not via a widened-visibility hook.
@MainActor
final class WatchLoopBrowserConsentTests: XCTestCase {
    /// Detector that always reports one meeting, active.
    private final class FixedDetector: MeetingDetecting {
        let meeting: DetectedMeeting
        init(_ meeting: DetectedMeeting) {
            self.meeting = meeting
        }

        func checkOnce() -> DetectedMeeting? {
            meeting
        }

        func isMeetingActive(_: DetectedMeeting) -> Bool {
            true
        }

        func reset(appName _: String?) {}
    }

    /// Counting consent responder — an `AppNotifying` whose `askToRecord` the
    /// `WatchLoop` consent gate calls. Records how often the user was prompted.
    private final class ConsentSpy: AppNotifying {
        private(set) var calls = 0
        /// The body of the most recent prompt, so a test can assert which app
        /// the user was actually asked about.
        private(set) var lastBody = ""
        private(set) var lastOfferedNever = false
        let answer: ConsentAnswer
        init(answer: ConsentAnswer) {
            self.answer = answer
        }

        func notify(title _: String, body _: String, urgency _: NotificationUrgency) {}

        // swiftlint:disable async_without_await
        @MainActor
        func askToRecord(title _: String, body: String, offersNever: Bool) async -> ConsentAnswer {
            calls += 1
            lastBody = body
            lastOfferedNever = offersNever
            return answer
        }
        // swiftlint:enable async_without_await
    }

    /// Detector whose reported meeting the test can swap mid-run, so a second
    /// meeting can appear while the first one's consent prompt is still parked.
    private final class SwappableDetector: MeetingDetecting {
        var meeting: DetectedMeeting?
        init(_ meeting: DetectedMeeting?) {
            self.meeting = meeting
        }

        func checkOnce() -> DetectedMeeting? {
            meeting
        }

        func isMeetingActive(_: DetectedMeeting) -> Bool {
            true
        }

        func reset(appName _: String?) {}
    }

    /// Consent responder that parks, like the real prompt does: `askToRecord`
    /// suspends until someone answers. The real one waits up to 60 s for a
    /// notification the user may never see.
    private final class ParkingConsentSpy: AppNotifying {
        private(set) var calls = 0
        /// Every answer handed to a parked prompt, in order.
        private(set) var resolutions: [Bool] = []
        private var continuation: CheckedContinuation<ConsentAnswer, Never>?

        var isParked: Bool {
            continuation != nil
        }

        func notify(title _: String, body _: String, urgency _: NotificationUrgency) {}

        @MainActor
        func askToRecord(title _: String, body _: String, offersNever _: Bool) async -> ConsentAnswer {
            calls += 1
            return await withCheckedContinuation { continuation in
                self.continuation = continuation
            }
        }

        /// Let the parked prompt expire unanswered, the way the real one does
        /// after `NotificationManager.consentPromptTimeout`.
        @discardableResult
        func expire() -> Bool {
            guard let continuation else { return false }
            self.continuation = nil
            continuation.resume(returning: .expired)
            return true
        }

        /// Same contract as `NotificationManager.resolveBrowserConsent`: true
        /// when a prompt was actually waiting.
        func resolveBrowserConsent(granted: Bool) -> Bool {
            guard let continuation else { return false }
            self.continuation = nil
            resolutions.append(granted)
            continuation.resume(returning: granted ? .granted : .declined)
            return true
        }
    }

    /// Built through the production synthesis rather than a hand-written
    /// literal: a browser meeting is carried under the concrete browser, and if
    /// that synthesis ever stopped carrying the consent flag these tests must go
    /// red with the detector's, not keep passing against a stale shape.
    private func browserMeeting(process: String = "Google Chrome") throws -> DetectedMeeting {
        let pattern = try XCTUnwrap(
            PowerAssertionDetector.defaultPatterns
                .first { $0.appName == AppMeetingPattern.browserMeetings.appName },
        )
        return DetectedMeeting(
            pattern: PowerAssertionDetector.meetingIdentity(pattern: pattern, processName: process),
            windowTitle: "\(process) Call",
            ownerName: process,
            windowPID: 5632,
        )
    }

    private func nativeMeeting() -> DetectedMeeting {
        DetectedMeeting(
            pattern: .zoom,
            windowTitle: "Zoom Meeting",
            ownerName: "zoom.us",
            windowPID: 4321,
        )
    }

    // MARK: - "Never for this app" (deny list)

    func testDeniedAppIsNeverPromptedEvenPastTheCooldown() async throws {
        // The time jump is the point: a decline goes quiet for ten minutes and
        // then asks again. Never must still be silent afterwards, so this fails
        // against an implementation that treats Never as a mere decline.
        let spy = ConsentSpy(answer: .granted)
        let store = InMemoryConsentDenyListStore(
            denyList: ConsentDenyList(denied: ["Fjordfox"]),
        )
        var now = Date()
        let (loop, recorder) = try makeLoop(
            detector: FixedDetector(browserMeeting(process: "Fjordfox")),
            spy: spy,
            denyListStore: store,
        ) { now }
        loop.start()
        await waitFor(spy.calls == 0, timeout: .milliseconds(500))
        now = now.addingTimeInterval(BrowserConsentPolicy().declineCooldown * 2)
        await waitFor(spy.calls == 0, timeout: .milliseconds(500))
        XCTAssertEqual(spy.calls, 0, "a denied app must never reach the prompt")
        XCTAssertFalse(recorder.startCalled, "and must never be recorded")
        loop.stop()
    }

    func testNeverRecordsTheDenialAndSilencesOnlyThatApp() async throws {
        let spy = ConsentSpy(answer: .never)
        let store = InMemoryConsentDenyListStore()
        let detector = try SwappableDetector(browserMeeting(process: "Fjordfox"))
        let (loop, recorder) = makeLoop(detector: detector, spy: spy, denyListStore: store)
        loop.start()
        await waitFor(spy.calls >= 1)
        await waitFor(store.denyList.isDenied("Fjordfox"), timeout: .seconds(1))
        XCTAssertTrue(store.denyList.isDenied("Fjordfox"))
        XCTAssertFalse(recorder.startCalled, "Never must not start a recording")

        // Control: the denial is about one app, not about browser meetings as a
        // whole. A global flag would pass the assertion above and fail here.
        // The proof is that a different browser still reaches the prompt; what
        // it is answered with is this spy's fixed `.never`, so asserting on the
        // list afterwards would only measure the spy.
        let callsAfterNever = spy.calls
        detector.meeting = try browserMeeting(process: "Brave Browser")
        await waitFor(spy.calls > callsAfterNever, timeout: .seconds(2))
        XCTAssertGreaterThan(spy.calls, callsAfterNever, "a browser the user never refused must still be asked")
        loop.stop()
    }

    func testRecordRemembersNothing() async throws {
        // Falsifiable against an answer switch that misroutes .granted into the
        // deny transition, which would silence the app the user just approved.
        let spy = ConsentSpy(answer: .granted)
        let store = InMemoryConsentDenyListStore()
        let (loop, _) = try makeLoop(
            detector: FixedDetector(browserMeeting(process: "Fjordfox")),
            spy: spy,
            denyListStore: store,
        )
        loop.start()
        await waitFor(spy.calls >= 1)
        XCTAssertEqual(store.denyList.denied, [], "Record is an answer about one call, not about the app")
        loop.stop()
    }

    private func makeLoop(
        detector: any MeetingDetecting,
        spy: any AppNotifying,
        consentPolicy: BrowserConsentPolicy = BrowserConsentPolicy(),
        denyListStore: any ConsentDenyListStoring = InMemoryConsentDenyListStore(),
        nowProvider: @escaping () -> Date = Date.init,
    ) -> (WatchLoop, MockRecorder) {
        let recorder = MockRecorder()
        recorder.mixPath = URL(fileURLWithPath: "/tmp/test_mix_\(UUID().uuidString).wav")
        let loop = WatchLoop(
            detector: detector,
            recorderFactory: { recorder },
            pollInterval: 0.05,
            endGracePeriod: 0.05,
            notifier: spy,
            nowProvider: nowProvider,
            consentPolicy: consentPolicy,
            denyListStore: denyListStore,
        )
        loop.permissionChecker = {
            HealthCheckResult(screenRecording: .healthy, microphone: .healthy)
        }
        return (loop, recorder)
    }

    func testBrowserMeetingRecordsWhenConsentGranted() async throws {
        let spy = ConsentSpy(answer: .granted)
        let (loop, recorder) = try makeLoop(detector: FixedDetector(browserMeeting()), spy: spy)
        loop.start()
        await waitFor(recorder.startCalled)
        XCTAssertTrue(recorder.startCalled, "granted consent must start recording")
        XCTAssertGreaterThanOrEqual(spy.calls, 1, "the user must have been prompted")
        loop.stop()
    }

    func testConsentPromptNamesTheConcreteBrowser() async throws {
        // Brave/Edge/Chromium share the one browser toggle, but each is its own
        // identity. The consent prompt is the surface that gates recording, so
        // it must name the actual browser: a Brave user has to recognise the
        // call rather than decline it as a phantom Chrome prompt.
        let spy = ConsentSpy(answer: .declined)
        let brave = try browserMeeting(process: "Brave Browser")
        let (loop, _) = makeLoop(detector: FixedDetector(brave), spy: spy)
        loop.start()
        await waitUntil(spy.calls >= 1)
        XCTAssertTrue(
            spy.lastBody.contains("Brave Browser"),
            "consent prompt must name the concrete browser, got: \(spy.lastBody)",
        )
        XCTAssertTrue(spy.lastOfferedNever, "a browser prompt keeps Never for this app")
        XCTAssertFalse(
            spy.lastBody.contains("Google Chrome"),
            "a Brave call must not be mislabeled as Google Chrome in the prompt",
        )
        loop.stop()
    }

    func testBrowserMeetingNotRecordedWhenConsentDenied() async throws {
        let spy = ConsentSpy(answer: .declined)
        let (loop, recorder) = try makeLoop(detector: FixedDetector(browserMeeting()), spy: spy)
        loop.start()
        // Well within the default 60 s decline cooldown: several polls happen,
        // but the prompt must fire once and recording must never start.
        await waitFor(spy.calls >= 1)
        try? await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertFalse(recorder.startCalled, "declined consent must not record")
        XCTAssertEqual(spy.calls, 1, "a decline must suppress re-prompts within the cooldown")
        loop.stop()
    }

    func testNativeMeetingNeverPromptsAndAutoStarts() async {
        let spy = ConsentSpy(answer: .declined) // would block recording IF consulted
        let (loop, recorder) = makeLoop(detector: FixedDetector(nativeMeeting()), spy: spy)
        loop.start()
        await waitFor(recorder.startCalled)
        XCTAssertTrue(recorder.startCalled, "native meetings keep auto-start")
        XCTAssertEqual(spy.calls, 0, "native meetings must never consult the consent prompt")
        loop.stop()
    }

    func testDeclinedBrowserMeetingRePromptsAfterCooldown() async throws {
        let spy = ConsentSpy(answer: .declined)
        let (loop, recorder) = try makeLoop(
            detector: FixedDetector(browserMeeting()),
            spy: spy,
            consentPolicy: BrowserConsentPolicy(declineCooldown: 0.15, expiryCooldown: 0.15),
        )
        loop.start()
        // With a 0.15 s cooldown and 0.05 s polls, a decline suppresses a few
        // polls, then the prompt re-appears — so calls climb past one over time.
        await waitFor(spy.calls >= 2, timeout: .seconds(2))
        XCTAssertGreaterThanOrEqual(spy.calls, 2, "prompt must re-appear once the cooldown elapses")
        XCTAssertFalse(recorder.startCalled)
        loop.stop()
    }

    // MARK: - A parked prompt must not stop the world (issue #543)

    /// The prompt is a notification the user may never see, and it stays open
    /// for `consentPromptTimeout`. While it was awaited inline in the poll
    /// loop, `checkOnce()` was not called at all for that minute: a Teams or
    /// Zoom call starting in that window went unrecorded. Worse, Google Meet
    /// raises the same WebRTC assertion on a page you cannot even join, so a
    /// failed join froze native detection for a minute.
    func testParkedConsentPromptDoesNotBlockANativeMeeting() async throws {
        let spy = ParkingConsentSpy()
        let detector = try SwappableDetector(browserMeeting())
        let (loop, recorder) = makeLoop(detector: detector, spy: spy)
        loop.start()

        await waitFor(spy.isParked)
        XCTAssertFalse(recorder.startCalled, "nothing may record while the question is open")

        // The browser call is still going, but the user has now joined a Zoom
        // call as well. That one needs no consent and must start immediately.
        detector.meeting = nativeMeeting()
        await waitFor(recorder.startCalled, timeout: .seconds(3))
        XCTAssertTrue(recorder.startCalled, "a native meeting must record while consent is still parked")
        XCTAssertTrue(spy.isParked, "and the browser prompt must still be waiting for its answer")

        _ = spy.resolveBrowserConsent(granted: false)
        loop.stop()
    }

    /// The same rule across detectors: the parked browser call from the first
    /// must not keep a mic-input call from the second from recording.
    func testParkedConsentPromptDoesNotBlindALaterDetector() async throws {
        let spy = ParkingConsentSpy()
        let assertions = try SwappableDetector(browserMeeting())
        let micInput = SwappableDetector(nil)
        let (loop, recorder) = makeLoop(
            detector: CompositeMeetingDetector([assertions, micInput]), spy: spy,
        )
        loop.start()

        await waitFor(spy.isParked)
        XCTAssertFalse(recorder.startCalled, "nothing may record while the question is open")

        micInput.meeting = nativeMeeting()
        await waitFor(recorder.startCalled, timeout: .seconds(3))
        XCTAssertTrue(recorder.startCalled, "a later detector's call must record while consent is parked")
        XCTAssertTrue(spy.isParked, "and the browser prompt must still be waiting for its answer")

        _ = spy.resolveBrowserConsent(granted: false)
        loop.stop()
    }

    /// Only one prompt per parked question. The WebRTC assertion re-detects the
    /// same call every poll, so a loop that no longer waits for the answer would
    /// otherwise post a fresh prompt every couple of seconds.
    func testParkedPromptIsNotRepostedOnEveryPoll() async throws {
        let spy = ParkingConsentSpy()
        let (loop, _) = try makeLoop(detector: SwappableDetector(browserMeeting()), spy: spy)
        loop.start()

        await waitFor(spy.isParked)
        try? await Task.sleep(nanoseconds: 300_000_000) // several 0.05 s polls
        XCTAssertEqual(spy.calls, 1, "a parked prompt must not be re-posted while it waits")

        _ = spy.resolveBrowserConsent(granted: false)
        loop.stop()
    }

    /// Answering the parked prompt starts the recording it was asked about.
    func testGrantingAParkedPromptStartsTheRecording() async throws {
        let spy = ParkingConsentSpy()
        let (loop, recorder) = try makeLoop(detector: SwappableDetector(browserMeeting()), spy: spy)
        loop.start()

        await waitFor(spy.isParked)
        XCTAssertFalse(recorder.startCalled)

        _ = spy.resolveBrowserConsent(granted: true)
        await waitFor(recorder.startCalled, timeout: .seconds(3))
        XCTAssertTrue(recorder.startCalled, "a granted prompt must still record")
        loop.stop()
    }

    /// The menu-bar item answers the same parked prompt as the notification
    /// (issue #814): a prompt hidden by Focus or screen sharing must still be
    /// answerable, and through the same `finishConsent` checks.
    func testGrantingFromTheMenuBarStartsTheParkedRecording() async throws {
        let spy = ParkingConsentSpy()
        let (loop, recorder) = try makeLoop(detector: SwappableDetector(browserMeeting()), spy: spy)
        XCTAssertFalse(loop.answerParkedConsent(granted: true, to: UUID()), "nothing to answer before a prompt parks")
        loop.start()

        await waitUntil(spy.isParked)
        XCTAssertEqual(loop.pendingConsentApp, "Google Chrome")

        let question = try XCTUnwrap(loop.pendingQuestion?.id)
        XCTAssertTrue(loop.answerParkedConsent(granted: true, to: question))
        await waitUntil(recorder.startCalled)
        XCTAssertTrue(recorder.startCalled, "a menu-bar grant must record")
        XCTAssertEqual(spy.resolutions, [true])
        XCTAssertNil(loop.pendingConsentApp, "the answered prompt must no longer show in the menu")
        loop.stop()
    }

    /// A "no" from the menu is an explicit decline, not a prompt left to
    /// expire: nothing records and the long decline cooldown applies.
    func testDecliningFromTheMenuBarRecordsNothing() async throws {
        let spy = ParkingConsentSpy()
        let (loop, recorder) = try makeLoop(detector: SwappableDetector(browserMeeting()), spy: spy)
        loop.start()

        await waitUntil(spy.isParked)
        let question = try XCTUnwrap(loop.pendingQuestion?.id)
        XCTAssertTrue(loop.answerParkedConsent(granted: false, to: question))
        await waitUntil(loop.pendingConsentApp == nil)
        XCTAssertEqual(spy.resolutions, [false])
        XCTAssertFalse(recorder.startCalled, "a menu-bar decline must not record")
        guard case let .suppressed(until) = loop.consentPolicy.decision(app: "Google Chrome", now: Date()) else {
            XCTFail("a menu-bar decline must suppress the next prompt")
            return
        }
        XCTAssertGreaterThan(
            until.timeIntervalSinceNow, BrowserConsentPolicy().expiryCooldown,
            "a decline's cooldown, not the short one an expiry gets",
        )
        loop.stop()
    }

    /// The point of telling the two apart: a prompt nobody answered must not
    /// buy the same silence as a refusal. The user was away, not opposed.
    func testAnExpiredPromptIsAskedAgainSoon() async throws {
        let spy = ParkingConsentSpy()
        let (loop, _) = try makeLoop(
            detector: SwappableDetector(browserMeeting()),
            spy: spy,
            consentPolicy: BrowserConsentPolicy(declineCooldown: 60, expiryCooldown: 0.1),
        )
        loop.start()

        await waitFor(spy.isParked)
        spy.expire()
        await waitFor(spy.calls >= 2, timeout: .seconds(3))
        XCTAssertGreaterThanOrEqual(spy.calls, 2, "an unanswered prompt must be re-asked once its short cooldown passes")

        _ = spy.resolveBrowserConsent(granted: false)
        loop.stop()
    }

    /// And the mirror image, with the same numbers: an explicit no stays quiet
    /// for the long cooldown. Without the distinction this test and the one
    /// above cannot both hold.
    func testAnExplicitDeclineStaysQuiet() async throws {
        let spy = ParkingConsentSpy()
        let (loop, _) = try makeLoop(
            detector: SwappableDetector(browserMeeting()),
            spy: spy,
            consentPolicy: BrowserConsentPolicy(declineCooldown: 60, expiryCooldown: 0.1),
        )
        loop.start()

        await waitFor(spy.isParked)
        _ = spy.resolveBrowserConsent(granted: false)
        try? await Task.sleep(nanoseconds: 500_000_000) // ten polls, five expiry cooldowns
        XCTAssertEqual(spy.calls, 1, "a refusal must not be re-asked within the decline cooldown")
        loop.stop()
    }

    /// Starting a manual recording takes the poll loop away too, so the same
    /// rule applies: nothing would be left to act on an answer.
    func testStartingAManualRecordingResolvesAParkedPrompt() async throws {
        let spy = ParkingConsentSpy()
        let (loop, _) = try makeLoop(detector: SwappableDetector(browserMeeting()), spy: spy)
        loop.start()

        await waitFor(spy.isParked)
        try await loop.startManualRecording(pid: 1234, appName: "Some App", title: "Ad-hoc")

        await waitFor(!spy.resolutions.isEmpty)
        XCTAssertEqual(spy.resolutions, [false])
        await loop.stopManualRecording()
    }

    /// Stopping the watch loop answers a parked prompt as a decline. Otherwise
    /// the question outlives the thing it was asked about: watching is off, yet
    /// a notification is still sitting there offering to record.
    func testStopResolvesAParkedPromptAsADecline() async throws {
        let spy = ParkingConsentSpy()
        let (loop, recorder) = try makeLoop(detector: SwappableDetector(browserMeeting()), spy: spy)
        loop.start()

        await waitFor(spy.isParked)
        loop.stop()

        await waitFor(!spy.resolutions.isEmpty)
        XCTAssertEqual(spy.resolutions, [false], "stopping must decline, never grant")
        XCTAssertFalse(recorder.startCalled)
    }
}
