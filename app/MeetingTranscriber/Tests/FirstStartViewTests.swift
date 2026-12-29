@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline
import SwiftUI
import ViewInspector
import XCTest

@MainActor
final class FirstStartViewTests: XCTestCase {
    private let mac = RecordingTestMac()

    private func makeView(
        _ settings: AppSettings,
        test: RecordingTest? = nil,
        isClaudeInstalled: Bool = true,
        watching: FirstStartWatching = .init(isOn: false, canStart: true) {},
        openSettings: @escaping (SettingsTab) -> Void = { _ in },
        onDone: @escaping () -> Void = {},
    ) -> FirstStartView {
        let notes = NotesProviderCheck { isClaudeInstalled }
        notes.refresh()
        return FirstStartView(
            settings: settings,
            test: test ?? RecordingTest(settings: settings, hooks: mac.hooks),
            notes: notes,
            watching: watching,
            openSettings: openSettings,
            onDone: onDone,
        )
    }

    private func texts(_ view: FirstStartView) throws -> [String] {
        try view.inspect().findAll(ViewType.Text.self).map { try $0.string() }
    }

    // MARK: - Settings

    func testTheLanguagePickersSetTheSettings() throws {
        let settings = try makeIsolatedSettings()
        settings.protocolProvider = .openAICompatible
        let view = makeView(settings)
        try view.inspect().find(viewWithAccessibilityIdentifier: SettingID.whisperKitLanguage.id).picker().select(value: "fr")
        try view.inspect().find(viewWithAccessibilityIdentifier: SettingID.notesLanguage.id).picker().select(value: "French")
        XCTAssertEqual(settings.whisperLanguage, "fr")
        XCTAssertEqual(settings.protocolLanguage, "French")
    }

    func testTheSpokenLanguageIsTheOneOfTheEngineInUse() throws {
        let settings = try makeIsolatedSettings()
        settings.transcriptionEngine = .parakeet
        try makeView(settings).inspect()
            .find(viewWithAccessibilityIdentifier: SettingID.parakeetLanguage.id).picker().select(value: "fr")
        XCTAssertEqual(settings.parakeetLanguage, "fr")
    }

    func testTheProviderPickerSetsTheProvider() throws {
        let settings = try makeIsolatedSettings()
        try makeView(settings).inspect()
            .find(viewWithAccessibilityIdentifier: SettingID.notesProvider.id).picker().select(value: ProtocolProvider?.some(.none))
        XCTAssertEqual(settings.protocolProvider, .none)
    }

    func testWithoutNotesThereIsNoLanguageForThem() throws {
        let settings = try makeIsolatedSettings()
        settings.protocolProvider = .none
        let view = makeView(settings)
        XCTAssertThrowsError(try view.inspect().find(viewWithAccessibilityIdentifier: SettingID.notesLanguage.id))
    }

    /// What the app does and what leaves the Mac, before anything is asked.
    func testItOpensWithWhatTheAppDoesAndWhatStaysHere() throws {
        let said = try texts(makeView(makeIsolatedSettings())).prefix(3).joined(separator: " ")
        XCTAssertTrue(said.contains("It notices calls in your meeting apps"), said)
        XCTAssertTrue(said.contains("Recordings and transcription stay on this Mac."), said)
    }

    func testEveryProviderIsExplained() throws {
        let said = try texts(makeView(makeIsolatedSettings()))
        for provider in ProtocolProvider.allCases where provider != .none {
            XCTAssertTrue(said.contains { $0.hasPrefix("\(provider.label): ") }, provider.label)
        }
    }

    // MARK: - Notes provider

    func testWithoutAProviderItSaysThatOnlyATranscriptComes() throws {
        let line = "Until you choose a provider, you get the transcript only."
        let settings = try makeIsolatedSettings()
        settings.protocolProvider = .none
        XCTAssertTrue(try texts(makeView(settings)).contains(line))
        settings.protocolProvider = .openAICompatible
        XCTAssertFalse(try texts(makeView(settings)).contains(line))
    }

    /// The note under the picker says it already.
    func testAnUnknownProviderIsExplainedOnce() throws {
        let defaults = InMemoryDefaults()
        defaults.set("providerOfALaterVersion", forKey: "protocolProvider")
        let said = try texts(makeView(AppSettings(defaults: defaults, keychain: StandInKeychain().access)))
        XCTAssertEqual(said.count { $0.contains("until you choose") || $0.hasPrefix("Until you choose") }, 1, "\(said)")
    }

    #if !APPSTORE
        func testAnInstalledClaudeCLIIsOneClickAway() throws {
            let settings = try makeIsolatedSettings()
            settings.protocolProvider = .none
            XCTAssertThrowsError(
                try makeView(settings, isClaudeInstalled: false).inspect()
                    .find(viewWithAccessibilityIdentifier: A11yID.firstStartUseClaudeButton),
            )

            let view = makeView(settings, isClaudeInstalled: true)
            try view.inspect().find(viewWithAccessibilityIdentifier: A11yID.firstStartUseClaudeButton).button().tap()
            XCTAssertEqual(settings.protocolProvider, .claudeCLI)
            XCTAssertThrowsError(try view.inspect().find(viewWithAccessibilityIdentifier: A11yID.firstStartUseClaudeButton))
        }

        func testAMissingClaudeCLIIsSaidWithTheWayToGetIt() throws {
            let settings = try makeIsolatedSettings()
            settings.protocolProvider = .claudeCLI
            let missing = makeView(settings, isClaudeInstalled: false)
            XCTAssertTrue(try texts(missing).contains("The Claude CLI was not found in the usual places"))
            XCTAssertNoThrow(try missing.inspect().find(viewWithAccessibilityIdentifier: A11yID.firstStartClaudeInstallLink))

            let found = makeView(settings, isClaudeInstalled: true)
            XCTAssertTrue(try texts(found).contains("The Claude CLI is installed"))
            XCTAssertThrowsError(try found.inspect().find(viewWithAccessibilityIdentifier: A11yID.firstStartClaudeInstallLink))
        }
    #endif

    func testTheButtonLeadsToTheNotesSettings() throws {
        let settings = try makeIsolatedSettings()
        settings.protocolProvider = .openAICompatible
        var opened: SettingsTab?
        let view = makeView(settings) { opened = $0 }
        try view.inspect().find(viewWithAccessibilityIdentifier: A11yID.firstStartNotesSettingsButton).button().tap()
        XCTAssertEqual(opened, .meetingNotes)
    }

    // MARK: - Test recording

    func testTheButtonRunsTheTestAndTheVerdictsShow() async throws {
        let settings = try makeIsolatedSettings()
        let test = RecordingTest(settings: settings, hooks: mac.hooks)
        let view = makeView(settings, test: test)
        mac.hear = { session, _ in
            RecordingTestMac.hearMicrophone(session)
            RecordingTestMac.hearAppZeros(session)
        }
        XCTAssertEqual(mac.micRequests, 0, "nothing is asked for before the click")
        try view.inspect().find(viewWithAccessibilityIdentifier: A11yID.recordingTestButton).button().tap()
        XCTAssertEqual(test.phase, .preparing)
        await waitFor(!test.isRunning, timeout: .seconds(5))
        for (track, title) in [("microphone", "Works"), ("app", "Silent")] {
            let row = try view.inspect().find(viewWithAccessibilityIdentifier: A11yID.recordingTestVerdict(track))
            XCTAssertNoThrow(try row.find(text: title))
        }
        XCTAssertNoThrow(try view.inspect().find(button: "Test Again"))
    }

    func testTheSameButtonStopsARunningTest() throws {
        let settings = try makeIsolatedSettings()
        let test = RecordingTest(settings: settings, hooks: mac.hooks)
        let view = makeView(settings, test: test)
        test.start()
        try view.inspect().find(button: "Stop Test").tap()
        XCTAssertEqual(test.phase, .idle)
    }

    func testVoiceOverHearsWhenToSpeakAndTheResult() throws {
        let test = try RecordingTest(settings: makeIsolatedSettings(), hooks: mac.hooks)
        var announced: [String] = []
        let hear: (String) -> Void = { announced.append($0) }
        let section = RecordingTestSection(test: test, announce: hear)
        let button = try section.inspect().find(viewWithAccessibilityIdentifier: A11yID.recordingTestButton)
        try button.callOnChange(oldValue: RecordingTest.Phase.idle, newValue: RecordingTest.Phase.preparing)
        XCTAssertEqual(announced, [])
        let levels = [-60, -30].map { RecordingTest.Phase.listening(.init(microphone: $0, app: $0)) }
        try button.callOnChange(oldValue: RecordingTest.Phase.preparing, newValue: levels[0])
        try button.callOnChange(oldValue: levels[0], newValue: levels[1])
        XCTAssertEqual(announced, ["Listening. Say a few words."], "once, not with every level")
        announced = []
        let outcome = RecordingTest.Outcome(microphone: .recorded, app: .onlyZeros)
        try button.callOnChange(oldValue: RecordingTest.Phase.preparing, newValue: RecordingTest.Phase.finished(outcome))
        XCTAssertEqual(announced, ["Your microphone: Works. Audio from other apps: Silent."])
    }

    /// A verdict with a pane to open leads there, and the output device comes up
    /// only after a second silent test.
    func testTheButtonsOfAVerdictOpenTheirPanes() async throws {
        let test = try RecordingTest(settings: makeIsolatedSettings(), hooks: mac.hooks)
        mac.hear = { session, _ in RecordingTestMac.hearAppZeros(session) }
        var opened: [SystemSettingsPane] = []
        let open: (SystemSettingsPane) -> Void = { opened.append($0) }
        let section = RecordingTestSection(test: test, openPane: open)
        await test.start()?.value
        try section.inspect().find(button: "Open Audio Permissions\u{2026}").tap()
        let sound = A11yID.recordingTestPaneButton("sound", track: "app")
        XCTAssertThrowsError(try section.inspect().find(viewWithAccessibilityIdentifier: sound))
        await test.start()?.value
        try section.inspect().find(viewWithAccessibilityIdentifier: sound).button().tap()

        mac.isMicAllowed = false
        await test.start()?.value
        try section.inspect().find(button: "Open Microphone Settings\u{2026}").tap()
        XCTAssertEqual(opened, [.screenCapture, .sound, .microphone])
    }

    /// Nothing moves under the pointer: the page is as high while a test runs, and
    /// after a good one, as before it.
    func testTheHeightStaysDuringATest() async throws {
        let settings = try makeIsolatedSettings()
        let test = RecordingTest(settings: settings, hooks: mac.hooks)
        let host = NSHostingView(
            rootView: Form { RecordingTestSection(test: test) }
                .formStyle(.grouped)
                .frame(width: 540)
                .fixedSize(horizontal: false, vertical: true),
        )
        func height() -> CGFloat {
            host.layoutSubtreeIfNeeded()
            return host.fittingSize.height
        }
        mac.hear = { [mac] session, _ in
            RecordingTestMac.hearMicrophone(session)
            RecordingTestMac.hearApp(session)
            mac.isFrozen = true
        }
        let before = height()
        XCTAssertGreaterThan(before, 100)
        test.start()
        XCTAssertEqual(height(), before, "starting")
        await waitFor(mac.isFrozen, timeout: .seconds(5))
        guard case .listening = test.phase else {
            XCTFail("\(test.phase)")
            return
        }
        XCTAssertEqual(height(), before, "listening")
        test.cancel()
        mac.hear = { session, _ in
            RecordingTestMac.hearMicrophone(session)
            RecordingTestMac.hearApp(session)
        }
        mac.isFrozen = false
        await test.start()?.value
        XCTAssertEqual(height(), before, "finished")
    }

    /// Also with what appears later: the hints of a provider and the verdicts of a test.
    func testTheWindowShowsEverythingWithoutScrolling() async throws {
        let settings = try makeIsolatedSettings()
        settings.protocolProvider = .none
        mac.isMicAllowed = false
        let test = RecordingTest(settings: settings, hooks: mac.hooks)
        let window = ScreenWindow(makeView(settings, test: test), visible: ScreenWindow.large)
        defer { window.close() }
        await waitFor(!window.scrolls)
        XCTAssertFalse(window.scrolls, "\(window.frame)")

        let opened = window.frame.height
        settings.protocolProvider = .openAICompatible
        await waitFor(window.frame.height > opened)
        XCTAssertGreaterThan(window.frame.height, opened)
        XCTAssertFalse(window.scrolls, "\(window.frame)")

        let withHints = window.frame.height
        await test.start()?.value
        await waitFor(window.frame.height > withHints)
        XCTAssertGreaterThan(window.frame.height, withHints)
        XCTAssertFalse(window.scrolls, "\(window.frame)")
    }

    func testOnASmallScreenTheFooterStaysInTheWindow() async throws {
        let window = try ScreenWindow(makeView(makeIsolatedSettings()), visible: ScreenWindow.small)
        defer { window.close() }
        await waitFor(window.frame.height == ScreenWindow.small.height)
        XCTAssertEqual(window.frame.height, ScreenWindow.small.height)
        XCTAssertTrue(window.scrolls)
        let page = try XCTUnwrap(window.page)
        XCTAssertGreaterThan(page.convert(page.bounds, to: nil).minY, 100, "room for the footer under the page")
    }

    /// Where the page scrolls, a click on Start Test brings what it leads to into sight.
    func testOnASmallScreenATestScrollsToItsRows() async throws {
        mac.isFrozen = true
        try await assertATestScrollsToTheEnd { $0.start() }
    }

    func testOnASmallScreenARefusalIsInSight() async throws {
        mac.isBusy = true
        try await assertATestScrollsToTheEnd { $0.start() }
    }

    /// The row of a silent side is taller than that of its level, and the form gives it
    /// a new view when the verdict comes.
    func testOnASmallScreenTheWholeVerdictOfASilentSideIsInSight() async throws {
        mac.hear = { session, _ in
            RecordingTestMac.hearMicrophone(session)
            RecordingTestMac.hearAppZeros(session)
        }
        try await assertATestScrollsToTheEnd { test in
            await test.start()?.value
            guard case .finished = test.phase else { return XCTFail("\(test.phase)") }
        }
    }

    private func assertATestScrollsToTheEnd(
        _ run: (RecordingTest) async -> Void, line: UInt = #line,
    ) async throws {
        let settings = try makeIsolatedSettings()
        let test = RecordingTest(settings: settings, hooks: mac.hooks)
        let window = ScreenWindow(makeView(settings, test: test), visible: ScreenWindow.small)
        defer { window.close() }
        await waitFor(window.frame.height == ScreenWindow.small.height)
        let page = try XCTUnwrap(window.page)
        let document = try XCTUnwrap(page.documentView)
        // Up to the margin under the last row.
        func isAtTheEnd() -> Bool {
            document.frame.height - page.contentView.bounds.maxY < 40
        }
        XCTAssertFalse(isAtTheEnd(), line: line)

        await run(test)
        // Not the moment before a new row makes the page taller.
        await waitFor(page.contentView.bounds.minY > 0)
        await waitFor(isAtTheEnd())
        XCTAssertTrue(isAtTheEnd(), "\(page.contentView.bounds) of \(document.frame.height)", line: line)
    }

    func testTheLevelBarStaysInItsRange() {
        XCTAssertEqual(RecordingTestSection.fraction(-120), 0)
        XCTAssertEqual(RecordingTestSection.fraction(-40), 0.5)
        XCTAssertEqual(RecordingTestSection.fraction(3), 1)
    }

    // MARK: - Closing

    func testNotNowClosesWithoutStarting() throws {
        var events: [String] = []
        let watching = FirstStartWatching(isOn: false, canStart: true) { events.append("start") }
        let close = { events.append("close") }
        let view = try makeView(makeIsolatedSettings(), watching: watching, onDone: close)
        try view.inspect().find(button: "Not Now").tap()
        XCTAssertEqual(events, ["close"])
    }

    /// The test lets go of its devices before macOS asks about the start.
    func testStartWatchingEndsTheTestStartsAndCloses() throws {
        let settings = try makeIsolatedSettings()
        let test = RecordingTest(settings: settings, hooks: mac.hooks)
        test.start()
        var events: [String] = []
        let watching = FirstStartWatching(isOn: false, canStart: true) { events.append("start, test \(test.isRunning)") }
        let close = { events.append("close") }
        let view = makeView(settings, test: test, watching: watching, onDone: close)
        try view.inspect().find(viewWithAccessibilityIdentifier: A11yID.firstStartWatchButton).button().tap()
        XCTAssertEqual(events, ["start, test false", "close"])
    }

    func testWhileWatchingThereIsOnlyDone() throws {
        var isClosed = false
        let watching = FirstStartWatching(isOn: true, canStart: true) { XCTFail("already watching") }
        let close = { isClosed = true }
        let view = try makeView(makeIsolatedSettings(), watching: watching, onDone: close)
        XCTAssertThrowsError(try view.inspect().find(button: "Start Watching"))
        XCTAssertThrowsError(try view.inspect().find(button: "Not Now"))
        try view.inspect().find(button: "Done").tap()
        XCTAssertTrue(isClosed)
    }

    /// By the keys themselves, in a window that is never shown.
    func testEscapeClosesAndReturnTakesTheDefault() throws {
        let settings = try makeIsolatedSettings()
        var events: [String] = []
        for isOn in [false, true] {
            let footer = FirstStartFooter(
                settings: settings,
                watching: .init(isOn: isOn, canStart: true) {},
                onStart: { events.append("start") },
                onDone: { events.append("close") },
            )
            let window = NSWindow(contentViewController: NSHostingController(rootView: footer))
            window.isReleasedWhenClosed = false
            window.layoutIfNeeded()
            for (character, code) in [("\u{1B}", UInt16(53)), ("\r", 36)] {
                let event = try XCTUnwrap(NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                    context: nil, characters: character, charactersIgnoringModifiers: character, isARepeat: false,
                    keyCode: code,
                ))
                XCTAssertTrue(window.performKeyEquivalent(with: event), "watching \(isOn), key \(code)")
            }
        }
        XCTAssertEqual(events, ["close", "start", "close", "close"])
    }

    /// Only some meeting apps are on from the start.
    func testItSaysWhereToChooseTheApps() throws {
        for isOn in [false, true] {
            let said = try texts(makeView(makeIsolatedSettings(), watching: .init(isOn: isOn, canStart: true) {}))
            XCTAssertTrue(said.contains("Choose the apps in Settings \u{2192} Meetings."), "\(said)")
        }
    }

    func testWatchingCannotStartDuringARecordingStartedByHand() throws {
        let view = try makeView(makeIsolatedSettings(), watching: .init(isOn: false, canStart: false) {})
        XCTAssertTrue(try view.inspect().find(button: "Start Watching").isDisabled())
    }

    func testTheCheckboxSetsAutoWatch() throws {
        let settings = try makeIsolatedSettings()
        XCTAssertFalse(settings.autoWatch)
        try makeView(settings).inspect()
            .find(viewWithAccessibilityIdentifier: SettingID.autoWatch.id).toggle().tap()
        XCTAssertTrue(settings.autoWatch)
    }

    /// The announced prompts are the ones a start by hand brings.
    func testTheAccessibilityPromptIsAnnouncedWhereItComes() throws {
        let settings = try makeIsolatedSettings()
        func announcesIt() throws -> Bool {
            try texts(makeView(settings)).contains { $0.contains("Accessibility") }
        }
        XCTAssertEqual(try announcesIt(), PermissionHealthCheck.accessibilityApplies)
        settings.watchTeams = false
        XCTAssertFalse(try announcesIt())
    }

    func testSettingsAsksForTheWindow() throws {
        let asked = expectation(forNotification: .showFirstStart, object: nil)
        try GeneralSettingsView(settings: makeIsolatedSettings()).inspect()
            .find(viewWithAccessibilityIdentifier: A11yID.showWelcomeWindowButton).button().tap()
        wait(for: [asked], timeout: 1)
    }
}
