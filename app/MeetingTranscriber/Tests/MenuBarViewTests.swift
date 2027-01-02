@testable import Core
@testable import MeetingTranscriber

// swiftlint:disable file_length
@testable import Pipeline
@testable import ProtocolGen
import ViewInspector
import XCTest

@MainActor
// swiftlint:disable:next attributes type_body_length
final class MenuBarViewTests: XCTestCase {
    // MARK: - Helpers

    private actor RetryNotionExporter: NotionExporting {
        private(set) var receivedPageIDs: [String?] = []

        func exportMeeting( // swiftlint:disable:this function_parameter_count
            title _: String, date _: Date?, tags _: [String], markdown _: String,
            transcript _: String?, existingPageID: String?,
            onPageCreated _: @Sendable (NotionPageResult) async -> Void,
        ) -> NotionPageResult {
            receivedPageIDs.append(existingPageID)
            return NotionPageResult(pageID: "page-1", url: "https://www.notion.so/page-1")
        }
    }

    private func makeStatus(
        state: TranscriberState = .idle,
        detail: String = "",
        meeting: MeetingInfo? = nil,
        protocolPath: String? = nil,
        error: String? = nil,
    ) -> TranscriberStatus {
        TranscriberStatus(
            version: 1,
            timestamp: "2024-01-01T00:00:00",
            state: state,
            detail: detail,
            meeting: meeting,
            protocolPath: protocolPath,
            error: error,
            audioPath: nil,
            pid: nil,
        )
    }

    private func makeView(
        status: TranscriberStatus? = nil,
        isWatching: Bool = false,
        pipelineQueue: PipelineQueue? = nil,
        updateChecker: UpdateChecker? = nil,
        onNameSpeakers: (() -> Void)? = nil,
        onStopManualRecording: (() -> Void)? = nil,
        onRecordMicrophone: @escaping () -> Void = {},
        onOpenProtocol: @escaping (URL) -> Void = { _ in },
        onQuit: @escaping () -> Void = {},
        noMic: Bool = false,
        manualRecordingPendingOrActive: Bool = false,
        notionExportEnabled: Bool = false,
        watchingAfterRecording: WatchingAfterRecording? = nil,
    ) throws -> MenuBarView {
        try MenuBarView(
            status: status,
            isWatching: isWatching,
            pipelineQueue: pipelineQueue ?? makeIsolatedQueue(),
            updateChecker: updateChecker,
            onStartStop: {},
            onRecordApp: {},
            onRecordMicrophone: onRecordMicrophone,
            noMic: noMic,
            manualRecordingPendingOrActive: manualRecordingPendingOrActive,
            onStopManualRecording: onStopManualRecording,
            onOpenProtocol: { onOpenProtocol($0.url) },
            onOpenProtocolsFolder: {},
            onOpenSettings: {},
            onNameSpeakers: onNameSpeakers,
            onProcessFiles: {},
            onDismissJob: { _ in },
            onQuit: onQuit,
            notionExportEnabled: notionExportEnabled,
            watchingAfterRecording: watchingAfterRecording,
        )
    }

    // MARK: - Start/Stop button

    func testIdleShowsStartWatching() throws {
        let sut = try makeView(status: makeStatus(state: .idle), isWatching: false)
        let body = try sut.inspect()
        XCTAssertNoThrow(try body.find(text: "Start Watching"))
    }

    func testWatchingShowsStopWatching() throws {
        let sut = try makeView(status: makeStatus(state: .watching), isWatching: true)
        let body = try sut.inspect()
        XCTAssertNoThrow(try body.find(text: "Stop Watching"))
    }

    /// During a manual recording Start Watching would be refused, and Stop
    /// Watching would claim that it is on. The item says what comes after.
    func testTheWatchItemDuringAManualRecordingIsAboutTheTimeAfterIt() async throws {
        let dir = try makeTempDirectory(prefix: "MenuBarViewTests")
        defer { try? FileManager.default.removeItem(at: dir) }
        let controller = makeWatchingController(logDir: dir)
        XCTAssertNil(controller.afterRecording, "no recording")
        _ = try await XCTUnwrap(controller.beginManualRecording(.microphone)).value

        for (item, resumes) in [
            ("Start Watching After Recording", true), // watching was never on
            ("Keep Watching Off After Recording", false),
            ("Start Watching After Recording", true), // it was turned off
        ] {
            let view = try makeView(
                status: makeStatus(state: .recording), watchingAfterRecording: controller.afterRecording,
            )
            let body = try view.inspect()
            XCTAssertThrowsError(try body.find(text: "Start Watching"))
            XCTAssertThrowsError(try body.find(text: "Stop Watching"))
            try body.find(button: item).tap()
            XCTAssertEqual(controller.resumesWatching, resumes, item)
        }
        await controller.finishForQuit()
    }

    // MARK: - Meeting info

    func testMeetingInfoShownWhenRecording() throws {
        let meeting = MeetingInfo(app: "Teams", title: "Standup", pid: 123)
        let sut = try makeView(status: makeStatus(state: .recording, meeting: meeting))
        let body = try sut.inspect()
        XCTAssertNoThrow(try body.find(text: "Standup"))
    }

    func testMeetingInfoHiddenWhenIdle() throws {
        let sut = try makeView(status: makeStatus(state: .idle))
        let body = try sut.inspect()
        XCTAssertThrowsError(try body.find(text: "Standup"))
    }

    // MARK: - Error display

    func testErrorShownWhenErrorState() throws {
        let sut = try makeView(status: makeStatus(state: .error, error: "Python crashed"))
        let body = try sut.inspect()
        XCTAssertNoThrow(try body.find(text: "Python crashed"))
    }

    func testErrorHiddenWhenNotErrorState() throws {
        let sut = try makeView(status: makeStatus(state: .recording, error: "stale error"))
        let body = try sut.inspect()
        XCTAssertThrowsError(try body.find(text: "stale error"))
    }

    // MARK: - Name Speakers button

    func testNameSpeakersButtonShownWhenWaiting() throws {
        // swiftlint:disable:next trailing_closure
        let sut = try makeView(status: makeStatus(state: .waitingForSpeakerNames), onNameSpeakers: {})
        let body = try sut.inspect()
        XCTAssertNoThrow(try body.find(text: "Name Speakers..."))
    }

    func testNameSpeakersButtonHiddenWhenIdle() throws {
        let sut = try makeView(status: makeStatus(state: .idle))
        let body = try sut.inspect()
        XCTAssertThrowsError(try body.find(text: "Name Speakers..."))
    }

    // MARK: - Pending browser consent (issue #814)

    func testPendingConsentItemAnswersThePrompt() throws {
        var answers: [Bool] = []
        let question = ConsentQuestion(app: "Google Chrome")
        var sut = try makeView(status: makeStatus(state: .watching), isWatching: true)
        sut.pendingConsent = PendingConsentMenuItem(question)
        sut.onAnswerPendingConsent = { shown, granted in
            XCTAssertEqual(shown, question.id)
            answers.append(granted)
        }
        let body = try sut.inspect()
        XCTAssertNoThrow(try body.find(text: "Meeting detected in Google Chrome"))
        XCTAssertNoThrow(try body.find(text: "Record This Meeting"))
        try body.find(viewWithAccessibilityIdentifier: A11yID.menuRecordPendingConsent).button().tap()
        try body.find(viewWithAccessibilityIdentifier: A11yID.menuDeclinePendingConsent).button().tap()
        XCTAssertEqual(answers, [true, false])
    }

    func testPendingConsentItemAsksAboutACallAsTheNotificationDoes() throws {
        var sut = try makeView(status: makeStatus(state: .watching), isWatching: true)
        sut.pendingConsent = PendingConsentMenuItem(ConsentQuestion(app: "FaceTime", call: .faceTime))
        let body = try sut.inspect()
        XCTAssertNoThrow(try body.find(text: "Call detected in FaceTime and Phone"))
        XCTAssertNoThrow(try body.find(text: "Record This Call"))
    }

    func testPendingConsentItemHiddenWithoutAPrompt() throws {
        let sut = try makeView(status: makeStatus(state: .watching), isWatching: true)
        let body = try sut.inspect()
        XCTAssertThrowsError(try body.find(viewWithAccessibilityIdentifier: A11yID.menuRecordPendingConsent))
    }

    // MARK: - A disk that fills up

    func testLowDiskSpaceLineIsShownOnlyWhileSet() throws {
        var sut = try makeView(status: makeStatus(state: .recording))
        XCTAssertThrowsError(try sut.inspect().find(text: "Disk almost full"))
        sut.lowDiskSpaceLine = "Disk almost full"
        XCTAssertNoThrow(try sut.inspect().find(text: "Disk almost full"))
    }

    // MARK: - A recording about to stop by itself

    func testKeepRecordingItemIsShownOnlyWhileTheRecordingIsAboutToStop() throws {
        var kept = 0
        var sut = try makeView(status: makeStatus(state: .recording))
        sut.onKeepRecording = { kept += 1 }
        XCTAssertThrowsError(try sut.inspect().find(viewWithAccessibilityIdentifier: A11yID.menuKeepRecording))
        let end = Date(timeIntervalSince1970: 1_000_000)
        sut.recordingStopsAt = end
        let body = try sut.inspect()
        XCTAssertNoThrow(try body.find(text: "Recording stops at \(end.formatted(date: .omitted, time: .shortened))"))
        try body.find(viewWithAccessibilityIdentifier: A11yID.menuKeepRecording).button().tap()
        XCTAssertEqual(kept, 1)
    }

    // MARK: - Caption warm-up

    func testCaptionWarmupLineShownOnlyWhilePreparing() throws {
        var sut = try makeView(status: makeStatus(state: .idle))
        XCTAssertThrowsError(try sut.inspect().find(text: "Preparing live captions\u{2026}"))
        sut.captionsPreparing = true
        XCTAssertNoThrow(try sut.inspect().find(text: "Preparing live captions\u{2026}"))
    }

    func testCaptionPausedLineShownOnlyWhilePaused() throws {
        var sut = try makeView(status: makeStatus(state: .recording))
        XCTAssertThrowsError(try sut.inspect().find(text: "Live captions paused (overlay hidden)"))
        sut.captionsPaused = true
        XCTAssertNoThrow(try sut.inspect().find(text: "Live captions paused (overlay hidden)"))
    }

    func testCaptionWaitingLineShownOnlyWhileWaiting() throws {
        var sut = try makeView(status: makeStatus(state: .recording))
        XCTAssertThrowsError(try sut.inspect().find(text: StandaloneCaptionsMenuItem.waitingLine))
        sut.captionsWaiting = true
        XCTAssertNoThrow(try sut.inspect().find(text: StandaloneCaptionsMenuItem.waitingLine))
    }

    // MARK: - Detail text

    func testDetailShownWhenNonEmpty() throws {
        let sut = try makeView(status: makeStatus(state: .watching, detail: "Checking Teams..."))
        let body = try sut.inspect()
        XCTAssertNoThrow(try body.find(text: "Checking Teams..."))
    }

    func testDetailHiddenWhenEmpty() throws {
        let sut = try makeView(status: makeStatus(state: .watching, detail: ""))
        let body = try sut.inspect()
        XCTAssertThrowsError(try body.find(text: "Checking Teams..."))
    }

    // MARK: - Protocol link

    func testOpenLastProtocolShownWhenPathPresent() throws {
        let sut = try makeView(status: makeStatus(state: .protocolReady, protocolPath: "/tmp/p.md"))
        let body = try sut.inspect()
        XCTAssertNoThrow(try body.find(text: "Open Last Notes"))
    }

    func testOpenLastProtocolHiddenWhenNoPath() throws {
        let sut = try makeView(status: makeStatus(state: .idle))
        let body = try sut.inspect()
        XCTAssertThrowsError(try body.find(text: "Open Last Notes"))
    }

    // MARK: - Static buttons always present

    func testSettingsButtonExists() throws {
        let sut = try makeView(status: makeStatus())
        let body = try sut.inspect()
        XCTAssertNoThrow(try body.find(text: "Settings..."))
    }

    func testOpenProtocolsFolderButtonExists() throws {
        let sut = try makeView(status: makeStatus())
        let body = try sut.inspect()
        XCTAssertNoThrow(try body.find(text: "Open Notes Folder"))
    }

    func testQuitButtonExists() throws {
        let sut = try makeView(status: makeStatus())
        let body = try sut.inspect()
        XCTAssertNoThrow(try body.find(text: "Quit"))
    }

    // MARK: - Record Microphone (issue #633)

    func testRecordMicrophoneButtonShownWhenIdle() throws {
        let sut = try makeView(status: makeStatus(state: .idle))
        let body = try sut.inspect()
        XCTAssertNoThrow(try body.find(button: "Record Microphone"))
    }

    func testRecordMicrophoneButtonCallsCallback() throws {
        var called = false
        // swiftlint:disable:next trailing_closure
        let sut = try makeView(status: makeStatus(state: .idle), onRecordMicrophone: { called = true })

        try sut.inspect().find(button: "Record Microphone").tap()

        XCTAssertTrue(called)
    }

    func testRecordMicrophoneButtonHiddenWhileRecording() throws {
        // Same rule as Record App...: the menu offers Stop Recording instead.
        let sut = try makeView(status: makeStatus(state: .recording))
        let body = try sut.inspect()
        XCTAssertThrowsError(try body.find(button: "Record Microphone"))
    }

    func testRecordMicrophoneButtonDisabledWhenNoMicIsSet() throws {
        // Visible but dead, on purpose: someone who set "No microphone" months
        // ago needs to see the entry to learn why it cannot run, and starting
        // anyway would record nothing.
        let sut = try makeView(status: makeStatus(state: .idle), noMic: true)

        let button = try sut.inspect().find(button: "Record Microphone")
        XCTAssertTrue(button.isDisabled())
    }

    func testRecordMicrophoneButtonDisabledWhileAManualStartIsStillInFlight() throws {
        // The window between registering a start and the loop existing. The
        // narrow `state == .recording` predicate misses it, leaving the item
        // enabled and the click silently dropped by the ownership guard.
        let sut = try makeView(status: makeStatus(state: .idle), manualRecordingPendingOrActive: true)

        let button = try sut.inspect().find(button: "Record Microphone")
        XCTAssertTrue(button.isDisabled())
    }

    func testRecordMicrophoneButtonEnabledWhenTheMicrophoneIsAllowed() throws {
        // Control for the assertion above: without it a button that was always
        // disabled would pass just as well.
        let sut = try makeView(status: makeStatus(state: .idle), noMic: false)

        let button = try sut.inspect().find(button: "Record Microphone")
        XCTAssertFalse(button.isDisabled())
    }

    // MARK: - Button tap callbacks

    func testStartStopButtonCallsCallback() throws {
        var called = false
        let sut = try MenuBarView(
            status: makeStatus(state: .idle),
            isWatching: false,
            pipelineQueue: makeIsolatedQueue(),
            updateChecker: nil,
            onStartStop: { called = true },
            onRecordApp: {},
            onRecordMicrophone: {},
            noMic: false,
            manualRecordingPendingOrActive: false,
            onStopManualRecording: nil,
            onOpenProtocol: { _ in },
            onOpenProtocolsFolder: {},
            onOpenSettings: {},
            onNameSpeakers: nil,
            onProcessFiles: {},
            onDismissJob: { _ in },
            onQuit: {},
        )
        let body = try sut.inspect()
        try body.find(button: "Start Watching").tap()
        XCTAssertTrue(called)
    }

    func testQuitButtonCallsCallback() throws {
        var called = false
        let sut = try MenuBarView(
            status: makeStatus(state: .idle),
            isWatching: false,
            pipelineQueue: makeIsolatedQueue(),
            updateChecker: nil,
            onStartStop: {},
            onRecordApp: {},
            onRecordMicrophone: {},
            noMic: false,
            manualRecordingPendingOrActive: false,
            onStopManualRecording: nil,
            onOpenProtocol: { _ in },
            onOpenProtocolsFolder: {},
            onOpenSettings: {},
            onNameSpeakers: nil,
            onProcessFiles: {},
            onDismissJob: { _ in },
            onQuit: { called = true },
        )
        let body = try sut.inspect()
        try body.find(button: "Quit").tap()
        XCTAssertTrue(called)
    }

    func testSettingsButtonCallsCallback() throws {
        var called = false
        let sut = try MenuBarView(
            status: makeStatus(state: .idle),
            isWatching: false,
            pipelineQueue: makeIsolatedQueue(),
            updateChecker: nil,
            onStartStop: {},
            onRecordApp: {},
            onRecordMicrophone: {},
            noMic: false,
            manualRecordingPendingOrActive: false,
            onStopManualRecording: nil,
            onOpenProtocol: { _ in },
            onOpenProtocolsFolder: {},
            onOpenSettings: { called = true },
            onNameSpeakers: nil,
            onProcessFiles: {},
            onDismissJob: { _ in },
            onQuit: {},
        )
        let body = try sut.inspect()
        try body.find(button: "Settings...").tap()
        XCTAssertTrue(called)
    }

    func testProtocolsFolderButtonCallsCallback() throws {
        var called = false
        let sut = try MenuBarView(
            status: makeStatus(state: .idle),
            isWatching: false,
            pipelineQueue: makeIsolatedQueue(),
            updateChecker: nil,
            onStartStop: {},
            onRecordApp: {},
            onRecordMicrophone: {},
            noMic: false,
            manualRecordingPendingOrActive: false,
            onStopManualRecording: nil,
            onOpenProtocol: { _ in },
            onOpenProtocolsFolder: { called = true },
            onOpenSettings: {},
            onNameSpeakers: nil,
            onProcessFiles: {},
            onDismissJob: { _ in },
            onQuit: {},
        )
        let body = try sut.inspect()
        try body.find(button: "Open Notes Folder").tap()
        XCTAssertTrue(called)
    }

    func testOpenLastProtocolButtonCallsCallback() throws {
        var openedURL: URL?
        let sut = try MenuBarView(
            status: makeStatus(state: .protocolReady, protocolPath: "/tmp/p.md"),
            isWatching: false,
            pipelineQueue: makeIsolatedQueue(),
            updateChecker: nil,
            onStartStop: {},
            onRecordApp: {},
            onRecordMicrophone: {},
            noMic: false,
            manualRecordingPendingOrActive: false,
            onStopManualRecording: nil,
            onOpenProtocol: { openedURL = $0.url },
            onOpenProtocolsFolder: {},
            onOpenSettings: {},
            onNameSpeakers: nil,
            onProcessFiles: {},
            onDismissJob: { _ in },
            onQuit: {},
        )
        let body = try sut.inspect()
        try body.find(button: "Open Last Notes").tap()
        XCTAssertEqual(openedURL, URL(fileURLWithPath: "/tmp/p.md"))
    }

    func testNameSpeakersButtonCallsCallback() throws {
        var called = false
        let sut = try MenuBarView(
            status: makeStatus(state: .waitingForSpeakerNames),
            isWatching: false,
            pipelineQueue: makeIsolatedQueue(),
            updateChecker: nil,
            onStartStop: {},
            onRecordApp: {},
            onRecordMicrophone: {},
            noMic: false,
            manualRecordingPendingOrActive: false,
            onStopManualRecording: nil,
            onOpenProtocol: { _ in },
            onOpenProtocolsFolder: {},
            onOpenSettings: {},
            onNameSpeakers: { called = true },
            onProcessFiles: {},
            onDismissJob: { _ in },
            onQuit: {},
        )
        let body = try sut.inspect()
        try body.find(button: "Name Speakers...").tap()
        XCTAssertTrue(called)
    }

    // MARK: - State label

    func testNilStatusShowsIdleLabel() throws {
        let sut = try makeView(status: nil)
        let body = try sut.inspect()
        XCTAssertNoThrow(try body.find(text: "Idle"))
    }

    func testMeetingAppAndPidShown() throws {
        let meeting = MeetingInfo(app: "Zoom", title: "Retro", pid: 456)
        let sut = try makeView(status: makeStatus(state: .recording, meeting: meeting))
        let body = try sut.inspect()
        let texts = body.findAll(ViewType.Text.self)
        let found = texts.contains { (try? $0.string())?.contains("Zoom") == true }
        XCTAssertTrue(found, "App name 'Zoom' should appear in meeting info")
    }

    // MARK: - Processing section

    func testProcessingSectionHiddenWhenNoJobs() throws {
        let sut = try makeView(status: makeStatus())
        let body = try sut.inspect()
        XCTAssertThrowsError(try body.find(text: "Processing"))
    }

    func testProcessingSectionShownWithActiveJob() throws {
        let queue = try makeIsolatedQueue()
        let job = PipelineJob(
            meetingTitle: "Standup",
            appName: "Teams",
            mixPath: URL(fileURLWithPath: "/tmp/mix.wav"),
            appPath: nil,
            micPath: nil,
            micDelay: 0,
        )
        queue.enqueue(job)
        queue.updateJobState(id: job.id, to: .transcribing)

        let sut = MenuBarView(
            status: makeStatus(),
            isWatching: false,
            pipelineQueue: queue,
            updateChecker: nil,
            onStartStop: {},
            onRecordApp: {},
            onRecordMicrophone: {},
            noMic: false,
            manualRecordingPendingOrActive: false,
            onStopManualRecording: nil,
            onOpenProtocol: { _ in },
            onOpenProtocolsFolder: {},
            onOpenSettings: {},
            onNameSpeakers: nil,
            onProcessFiles: {},
            onDismissJob: { _ in },
            onQuit: {},
        )
        let body = try sut.inspect()
        XCTAssertNoThrow(try body.find(text: "Processing"))
        XCTAssertNoThrow(try body.find(text: "Standup"))
        XCTAssertNoThrow(try body.find(text: "Transcribing... 0s"))
    }

    func testDismissButtonShownForCompletedJob() throws {
        let queue = try makeIsolatedQueue()
        let job = PipelineJob(
            meetingTitle: "Retro",
            appName: "Zoom",
            mixPath: URL(fileURLWithPath: "/tmp/mix.wav"),
            appPath: nil,
            micPath: nil,
            micDelay: 0,
        )
        queue.enqueue(job)
        queue.updateJobState(id: job.id, to: .done)

        let sut = MenuBarView(
            status: makeStatus(),
            isWatching: false,
            pipelineQueue: queue,
            updateChecker: nil,
            onStartStop: {},
            onRecordApp: {},
            onRecordMicrophone: {},
            noMic: false,
            manualRecordingPendingOrActive: false,
            onStopManualRecording: nil,
            onOpenProtocol: { _ in },
            onOpenProtocolsFolder: {},
            onOpenSettings: {},
            onNameSpeakers: nil,
            onProcessFiles: {},
            onDismissJob: { _ in },
            onQuit: {},
        )
        let body = try sut.inspect()
        XCTAssertNoThrow(try body.find(text: "Dismiss"))
    }

    func testProcessFilesButtonCallsCallback() throws {
        var called = false
        let sut = try MenuBarView(
            status: makeStatus(),
            isWatching: false,
            pipelineQueue: makeIsolatedQueue(),
            updateChecker: nil,
            onStartStop: {},
            onRecordApp: {},
            onRecordMicrophone: {},
            noMic: false,
            manualRecordingPendingOrActive: false,
            onStopManualRecording: nil,
            onOpenProtocol: { _ in },
            onOpenProtocolsFolder: {},
            onOpenSettings: {},
            onNameSpeakers: nil,
            onProcessFiles: { called = true },
            onDismissJob: { _ in },
            onQuit: {},
        )
        let body = try sut.inspect()
        try body.find(button: "Process Audio/Video Files...").tap()
        XCTAssertTrue(called)
    }

    func testDismissButtonCallsCallbackWithJobID() throws {
        let queue = try makeIsolatedQueue()
        let job = PipelineJob(
            meetingTitle: "Standup",
            appName: "Teams",
            mixPath: URL(fileURLWithPath: "/tmp/mix.wav"),
            appPath: nil,
            micPath: nil,
            micDelay: 0,
        )
        queue.enqueue(job)
        queue.updateJobState(id: job.id, to: .done)

        var dismissedID: UUID?
        let sut = MenuBarView(
            status: makeStatus(),
            isWatching: false,
            pipelineQueue: queue,
            updateChecker: nil,
            onStartStop: {},
            onRecordApp: {},
            onRecordMicrophone: {},
            noMic: false,
            manualRecordingPendingOrActive: false,
            onStopManualRecording: nil,
            onOpenProtocol: { _ in },
            onOpenProtocolsFolder: {},
            onOpenSettings: {},
            onNameSpeakers: nil,
            onProcessFiles: {},
            onDismissJob: { dismissedID = $0 },
            onQuit: {},
        )
        let body = try sut.inspect()
        try body.find(button: "Dismiss").tap()
        XCTAssertEqual(dismissedID, job.id)
    }

    func testDismissButtonShownForErrorJob() throws {
        let queue = try makeIsolatedQueue()
        let job = PipelineJob(
            meetingTitle: "Sprint",
            appName: "Webex",
            mixPath: URL(fileURLWithPath: "/tmp/mix.wav"),
            appPath: nil,
            micPath: nil,
            micDelay: 0,
        )
        queue.enqueue(job)
        queue.updateJobState(id: job.id, to: .error, error: "Failed")

        let sut = MenuBarView(
            status: makeStatus(),
            isWatching: false,
            pipelineQueue: queue,
            updateChecker: nil,
            onStartStop: {},
            onRecordApp: {},
            onRecordMicrophone: {},
            noMic: false,
            manualRecordingPendingOrActive: false,
            onStopManualRecording: nil,
            onOpenProtocol: { _ in },
            onOpenProtocolsFolder: {},
            onOpenSettings: {},
            onNameSpeakers: nil,
            onProcessFiles: {},
            onDismissJob: { _ in },
            onQuit: {},
        )
        let body = try sut.inspect()
        XCTAssertNoThrow(try body.find(text: "Dismiss"))
        XCTAssertNoThrow(try body.find(text: "Failed"))
    }

    /// Retry is the only way to run a failed job again without importing its
    /// audio by hand. The queue has its own logDir: the default one is the
    /// app's real data folder.
    ///
    /// Each row carries its own identifier, so the second row's button retries
    /// the second job and leaves the first alone.
    func testRetryButtonRequeuesTheJobOfItsOwnRow() throws {
        let dir = try makeTempDirectory(prefix: "menubar_retry_test")
        let queue = PipelineQueue(logDir: dir)
        let first = try queue.insertJobForTesting(mixPath: emptyFile("first_mix.wav", in: dir), state: .error, error: "Failed")
        let second = try queue.insertJobForTesting(mixPath: emptyFile("second_mix.wav", in: dir), state: .error, error: "Failed")

        let sut = try makeView(status: makeStatus(), pipelineQueue: queue)
        try sut.inspect()
            .find(viewWithAccessibilityIdentifier: A11yID.jobRetryButton(1))
            .button()
            .tap()

        XCTAssertEqual(queue.jobs.first { $0.id == second }?.state, .waiting, "Retry did not requeue its own row's job")
        XCTAssertEqual(queue.jobs.first { $0.id == first }?.state, .error, "Retry requeued another row's job")
    }

    /// The queue refuses it for an answer that leaves voices out and is at work.
    func testCancelIsNotOfferedWhileVoicesAreBeingLeftOut() throws {
        let dir = try makeTempDirectory(prefix: "menubar_cancel_test")
        let queue = PipelineQueue(logDir: dir)
        try queue.insertJobForTesting(mixPath: emptyFile("mix.wav", in: dir), state: .generatingProtocol)
        XCTAssertNoThrow(try makeView(status: makeStatus(), pipelineQueue: queue).inspect().find(button: "Cancel"))
        var data = PipelineQueue.SpeakerNamingData(
            jobID: queue.jobs[0].id, meetingTitle: "Sync", mapping: ["SPEAKER_0": "SPEAKER_0"],
            speakingTimes: [:], embeddings: [:], audioPath: nil, segments: [], participants: [], isDualSource: false,
        )
        data.transcript = PipelineQueue.SpeakerNamingData.TranscriptSource(segments: [])
        queue.jobs[0].leaveOutAnswer = LeaveOutAnswer(leavingOut: ["SPEAKER_0"], names: [:], of: data)
        XCTAssertNotNil(queue.jobs[0].leaveOutAnswer, "test premise")

        XCTAssertThrowsError(try makeView(status: makeStatus(), pipelineQueue: queue).inspect().find(button: "Cancel"))
    }

    /// The button follows the queue's own check rather than the job's state,
    /// so it is absent for a failed job the queue would refuse to retry. The
    /// full set of refusals is covered on the queue; this is the one case a
    /// button keyed on the state alone would get wrong.
    func testRetryButtonIsAbsentForAFailedJobTheQueueWouldRefuse() throws {
        let dir = try makeTempDirectory(prefix: "menubar_retry_absent_test")
        let queue = PipelineQueue(logDir: dir)
        let mixPath = try emptyFile("shared_mix.wav", in: dir)
        queue.insertJobForTesting(mixPath: mixPath, state: .transcribing)
        queue.insertJobForTesting(mixPath: mixPath, state: .error, error: "This recording is already being processed")

        let body = try makeView(status: makeStatus(), pipelineQueue: queue).inspect()

        XCTAssertThrowsError(
            try body.find(viewWithAccessibilityIdentifier: A11yID.jobRetryButton(1)),
            "Retry offered while another job is still transcribing the same recording",
        )
    }

    /// The Retry row is shown from the job's recorded state and the queue's
    /// bookkeeping alone. The audio path here does not exist, so a view that
    /// asked the file system would hide the row, and a view body must not do
    /// that: the recording can sit on a network volume. The retry re-checks
    /// the file itself when it runs.
    func testFailedJobRetryRowIsOfferedWithoutAskingTheFileSystem() throws {
        let queue = try makeIsolatedQueue()
        queue.insertJobForTesting(
            mixPath: URL(fileURLWithPath: "/nonexistent-volume/recordings/gone_mix.wav"),
            state: .error, error: "Failed",
        )

        let body = try makeView(status: makeStatus(), pipelineQueue: queue).inspect()

        XCTAssertNoThrow(
            try body.find(viewWithAccessibilityIdentifier: A11yID.jobRetryButton(0)),
            "the Retry row was decided by a file system check in the view body",
        )
    }

    private func emptyFile(_ name: String, in dir: URL) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try Data().write(to: url)
        return url
    }

    func testWarningJobShowsWarningText() throws {
        let queue = try makeIsolatedQueue()
        let job = PipelineJob(
            meetingTitle: "Standup",
            appName: "Teams",
            mixPath: URL(fileURLWithPath: "/tmp/mix.wav"),
            appPath: nil,
            micPath: nil,
            micDelay: 0,
        )
        var warningJob = job
        warningJob.warnings.append("Diarization failed — speakers not identified")
        warningJob.state = .done
        queue.enqueue(warningJob)

        let sut = MenuBarView(
            status: makeStatus(),
            isWatching: false,
            pipelineQueue: queue,
            updateChecker: nil,
            onStartStop: {},
            onRecordApp: {},
            onRecordMicrophone: {},
            noMic: false,
            manualRecordingPendingOrActive: false,
            onStopManualRecording: nil,
            onOpenProtocol: { _ in },
            onOpenProtocolsFolder: {},
            onOpenSettings: {},
            onNameSpeakers: nil,
            onProcessFiles: {},
            onDismissJob: { _ in },
            onQuit: {},
        )
        let body = try sut.inspect()
        XCTAssertNoThrow(try body.find(text: "Diarization failed — speakers not identified"))
    }

    // MARK: - Record App button

    func testRecordAppButtonExistsWhenIdle() throws {
        let sut = try makeView(status: makeStatus(state: .idle))
        let body = try sut.inspect()
        XCTAssertNoThrow(try body.find(text: "Record App..."))
    }

    func testRecordAppButtonHiddenDuringRecording() throws {
        let sut = try makeView(status: makeStatus(state: .recording))
        let body = try sut.inspect()
        XCTAssertThrowsError(try body.find(text: "Record App..."))
    }

    func testRecordAppButtonCallsCallback() throws {
        var called = false
        let sut = try MenuBarView(
            status: makeStatus(state: .idle),
            isWatching: false,
            pipelineQueue: makeIsolatedQueue(),
            updateChecker: nil,
            onStartStop: {},
            onRecordApp: { called = true },
            onRecordMicrophone: {},
            noMic: false,
            manualRecordingPendingOrActive: false,
            onStopManualRecording: nil,
            onOpenProtocol: { _ in },
            onOpenProtocolsFolder: {},
            onOpenSettings: {},
            onNameSpeakers: nil,
            onProcessFiles: {},
            onDismissJob: { _ in },
            onQuit: {},
        )
        let body = try sut.inspect()
        try body.find(button: "Record App...").tap()
        XCTAssertTrue(called)
    }

    // MARK: - Stop Recording button (manual)

    func testStopRecordingButtonVisibleDuringManualRecording() throws {
        // swiftlint:disable:next trailing_closure
        let sut = try makeView(status: makeStatus(state: .recording), onStopManualRecording: {})
        let body = try sut.inspect()
        XCTAssertNoThrow(try body.find(text: "Stop Recording"))
    }

    func testStopRecordingButtonHiddenWhenNoManualRecording() throws {
        let sut = try makeView(status: makeStatus(state: .recording))
        let body = try sut.inspect()
        XCTAssertThrowsError(try body.find(text: "Stop Recording"))
    }

    func testStopRecordingButtonCallsCallback() throws {
        var called = false
        let sut = try MenuBarView(
            status: makeStatus(state: .recording),
            isWatching: false,
            pipelineQueue: makeIsolatedQueue(),
            updateChecker: nil,
            onStartStop: {},
            onRecordApp: {},
            onRecordMicrophone: {},
            noMic: false,
            manualRecordingPendingOrActive: false,
            onStopManualRecording: { called = true },
            onOpenProtocol: { _ in },
            onOpenProtocolsFolder: {},
            onOpenSettings: {},
            onNameSpeakers: nil,
            onProcessFiles: {},
            onDismissJob: { _ in },
            onQuit: {},
        )
        let body = try sut.inspect()
        try body.find(button: "Stop Recording").tap()
        XCTAssertTrue(called)
    }

    // MARK: - Update indicator

    private func checkerWithUpdate(installedCask: HomebrewCask? = nil) throws -> UpdateChecker {
        let checker = UpdateChecker(provider: MockUpdateProvider(), installedCask: installedCask)
        checker.availableUpdate = try ReleaseInfo(
            tagName: "v1.0.0",
            name: "Release v1.0.0",
            prerelease: false,
            htmlURL: XCTUnwrap(URL(string: "https://github.com/pasrom/meeting-transcriber/releases/tag/v1.0.0")),
            dmgURL: URL(string: "https://example.com/app.dmg"),
        )
        return checker
    }

    func testUpdateIndicatorShownWhenUpdateAvailable() throws {
        let sut = try makeView(status: makeStatus(), updateChecker: checkerWithUpdate())
        let body = try sut.inspect()
        XCTAssertNoThrow(try body.find(text: "Update Available: v1.0.0"))
        // Control for the two "hidden" tests below: the prefix search they
        // rely on does find the indicator when it is shown.
        XCTAssertNoThrow(try findUpdateIndicator(in: body))
    }

    func testUpdateIndicatorSaysItCopiesBrewCommandForHomebrewInstall() throws {
        let sut = try makeView(
            status: makeStatus(),
            updateChecker: checkerWithUpdate(installedCask: .stable),
        )
        let body = try sut.inspect()
        XCTAssertNoThrow(try body.find(text: "Update Available: v1.0.0 (Copy brew Command)"))
    }

    func testUpdateIndicatorHiddenWhenNoUpdate() throws {
        let checker = UpdateChecker(provider: MockUpdateProvider())

        let sut = try makeView(status: makeStatus(), updateChecker: checker)
        let body = try sut.inspect()
        XCTAssertThrowsError(try findUpdateIndicator(in: body))
    }

    func testUpdateIndicatorHiddenWhenNoChecker() throws {
        let sut = try makeView(status: makeStatus())
        let body = try sut.inspect()
        XCTAssertThrowsError(try findUpdateIndicator(in: body))
    }

    /// The update indicator, found by prefix: `find(text:)` matches the whole
    /// string, and the indicator always carries the version tag, so the bare
    /// label is absent in every state and a "hidden" assertion on it could
    /// never fail.
    private func findUpdateIndicator(in body: InspectableView<some BaseViewType>) throws {
        _ = try body.find(ViewType.Text.self) { try $0.string().hasPrefix("Update Available:") }
    }

    // MARK: - Process Files button

    func testProcessFilesButtonAlwaysExists() throws {
        let sut = try makeView(status: makeStatus(state: .idle))
        let body = try sut.inspect()
        XCTAssertNoThrow(try body.find(text: "Process Audio/Video Files..."))
    }

    // MARK: - Error job display

    func testErrorJobShowsErrorMessage() throws {
        let queue = try makeIsolatedQueue()
        let job = PipelineJob(
            meetingTitle: "Broken",
            appName: "Teams",
            mixPath: URL(fileURLWithPath: "/tmp/mix.wav"),
            appPath: nil, micPath: nil, micDelay: 0,
        )
        queue.enqueue(job)
        queue.updateJobState(id: job.id, to: .error, error: "Transcription failed")

        let sut = MenuBarView(
            status: makeStatus(),
            isWatching: false,
            pipelineQueue: queue,
            updateChecker: nil,
            onStartStop: {},
            onRecordApp: {},
            onRecordMicrophone: {},
            noMic: false,
            manualRecordingPendingOrActive: false,
            onStopManualRecording: nil,
            onOpenProtocol: { _ in },
            onOpenProtocolsFolder: {},
            onOpenSettings: {},
            onNameSpeakers: nil,
            onProcessFiles: {},
            onDismissJob: { _ in },
            onQuit: {},
        )
        let body = try sut.inspect()
        XCTAssertNoThrow(try body.find(text: "Transcription failed"))
    }

    // MARK: - Record/Stop button mutual exclusion

    func testRecordAppAndStopBothHiddenDuringAutoRecording() throws {
        let sut = try makeView(status: makeStatus(state: .recording), onStopManualRecording: nil)
        let body = try sut.inspect()
        XCTAssertThrowsError(try body.find(text: "Record App..."))
        XCTAssertThrowsError(try body.find(text: "Stop Recording"))
    }

    func testStopRecordingReplacesRecordAppButton() throws {
        // swiftlint:disable:next trailing_closure
        let sut = try makeView(status: makeStatus(state: .idle), onStopManualRecording: {})
        let body = try sut.inspect()
        XCTAssertNoThrow(try body.find(text: "Stop Recording"))
        XCTAssertThrowsError(try body.find(text: "Record App..."))
    }

    // MARK: - Job state labels

    func testWaitingJobShowsWaitingLabel() throws {
        let queue = try makeIsolatedQueue()
        let job = PipelineJob(
            meetingTitle: "Standup",
            appName: "Teams",
            mixPath: URL(fileURLWithPath: "/tmp/mix.wav"),
            appPath: nil, micPath: nil, micDelay: 0,
        )
        queue.enqueue(job)

        let sut = try makeView(status: makeStatus(), pipelineQueue: queue)
        let body = try sut.inspect()
        XCTAssertNoThrow(try body.find(text: "Waiting..."))
    }

    func testCancelButtonShownForWaitingJob() throws {
        let queue = try makeIsolatedQueue()
        let job = PipelineJob(
            meetingTitle: "Sprint",
            appName: "Zoom",
            mixPath: URL(fileURLWithPath: "/tmp/mix.wav"),
            appPath: nil, micPath: nil, micDelay: 0,
        )
        queue.enqueue(job)

        let sut = try makeView(status: makeStatus(), pipelineQueue: queue)
        let body = try sut.inspect()
        XCTAssertNoThrow(try body.find(button: "Cancel"))
    }

    func testJobRowDoesNotContainSpacerOrHStack() throws {
        // This checks the SwiftUI structure; ViewInspector cannot verify native
        // NSMenu hit-testing or which row macOS highlights on hover.
        let queue = try makeIsolatedQueue()
        let job = PipelineJob(
            meetingTitle: "Sprint",
            appName: "Zoom",
            mixPath: URL(fileURLWithPath: "/tmp/mix.wav"),
            appPath: nil, micPath: nil, micDelay: 0,
        )
        queue.enqueue(job)

        let sut = try makeView(status: makeStatus(), pipelineQueue: queue)
        let body = try sut.inspect()
        XCTAssertThrowsError(try body.find(ViewType.Spacer.self))
        XCTAssertThrowsError(try body.find(ViewType.HStack.self))
    }

    func testCompletedQueueShowsCompletedHeader() throws {
        let dir = try makeTempDirectory(prefix: "menubar_completed_test")
        let queue = PipelineQueue(logDir: dir)
        var job = PipelineJob(
            meetingTitle: "Sprint",
            appName: "Zoom",
            mixPath: URL(fileURLWithPath: "/tmp/mix.wav"),
            appPath: nil, micPath: nil, micDelay: 0,
        )
        job.state = .done
        queue.insertJobForTesting(job)

        let sut = try makeView(status: makeStatus(), pipelineQueue: queue)
        let body = try sut.inspect()
        XCTAssertNoThrow(try body.find(text: "Completed"))
    }

    func testJobLabelsAndCancelArePresent() throws {
        let dir = try makeTempDirectory(prefix: "menubar_job_label_test")
        let queue = PipelineQueue(logDir: dir)
        let job = PipelineJob(
            meetingTitle: "Sprint",
            appName: "Zoom",
            mixPath: URL(fileURLWithPath: "/tmp/mix.wav"),
            appPath: nil, micPath: nil, micDelay: 0,
        )
        queue.enqueue(job)

        let body = try makeView(status: makeStatus(), pipelineQueue: queue).inspect()
        XCTAssertNoThrow(try body.find(text: "Sprint"))
        XCTAssertNoThrow(try body.find(text: "Waiting..."))
        XCTAssertFalse(try body.find(button: "Cancel").isDisabled())
    }

    /// Every job is a run of flat menu items, so the only thing that tells one
    /// job's Cancel / Retry / Dismiss from the next is the separator between them.
    func testJobsAreSeparatedByADivider() throws {
        let dir = try makeTempDirectory(prefix: "menubar_job_divider_test")
        let queue = PipelineQueue(logDir: dir)
        func dividerCount() throws -> Int {
            try makeView(status: makeStatus(), pipelineQueue: queue).inspect()
                .findAll(ViewType.Divider.self).count
        }
        let first = try PipelineJob(
            meetingTitle: "First", appName: "Teams",
            mixPath: emptyFile("first_mix.wav", in: dir),
            appPath: nil, micPath: nil, micDelay: 0,
        )
        queue.enqueue(first)
        let withOneJob = try dividerCount()

        let second = try PipelineJob(
            meetingTitle: "Second", appName: "Zoom",
            mixPath: emptyFile("second_mix.wav", in: dir),
            appPath: nil, micPath: nil, micDelay: 0,
        )
        queue.enqueue(second)

        XCTAssertEqual(try dividerCount(), withOneJob + 1)
    }

    func testCancelButtonCancelsOnlyItsOwnJob() throws {
        let dir = try makeTempDirectory(prefix: "menubar_cancel_test")
        let queue = PipelineQueue(logDir: dir)
        let first = try PipelineJob(
            meetingTitle: "First", appName: "Teams",
            mixPath: emptyFile("first_mix.wav", in: dir),
            appPath: nil, micPath: nil, micDelay: 0,
        )
        let second = try PipelineJob(
            meetingTitle: "Second", appName: "Zoom",
            mixPath: emptyFile("second_mix.wav", in: dir),
            appPath: nil, micPath: nil, micDelay: 0,
        )
        queue.enqueue(first)
        queue.enqueue(second)

        let body = try makeView(status: makeStatus(), pipelineQueue: queue).inspect()
        let cancelButtons = body.findAll(ViewType.Button.self).filter { button in
            (try? button.labelView().text().string()) == "Cancel"
        }
        XCTAssertEqual(cancelButtons.count, 2)
        try cancelButtons[1].tap()

        XCTAssertTrue(queue.jobs.contains { $0.id == first.id })
        XCTAssertFalse(queue.jobs.contains { $0.id == second.id })
    }

    func testActiveJobProgressLabelRendersTiming() throws {
        let dir = try makeTempDirectory(prefix: "menu_active_progress_test")
        let queue = PipelineQueue(logDir: dir)
        let job = PipelineJob(
            meetingTitle: "Sprint",
            appName: "Zoom",
            mixPath: URL(fileURLWithPath: "/tmp/mix.wav"),
            appPath: nil, micPath: nil, micDelay: 0,
        )
        queue.enqueue(job)
        queue.updateJobState(id: job.id, to: .transcribing)

        let sut = try makeView(status: makeStatus(), pipelineQueue: queue)
        let body = try sut.inspect()
        XCTAssertNoThrow(try body.find(button: "Cancel"))
        XCTAssertNoThrow(try body.find(text: "Sprint"))
        // Prefix, not the exact seconds: a loaded runner can take a second
        // between `updateJobState` and `inspect()`.
        XCTAssertNoThrow(try body.find(ViewType.Text.self) { try $0.string().hasPrefix("Transcribing... ") })
    }

    func testCancelButtonHiddenForDoneJob() throws {
        let queue = try makeIsolatedQueue()
        let job = PipelineJob(
            meetingTitle: "Sprint",
            appName: "Zoom",
            mixPath: URL(fileURLWithPath: "/tmp/mix.wav"),
            appPath: nil, micPath: nil, micDelay: 0,
        )
        queue.enqueue(job)
        queue.updateJobState(id: job.id, to: .done)

        let sut = try makeView(status: makeStatus(), pipelineQueue: queue)
        let body = try sut.inspect()
        XCTAssertThrowsError(try body.find(button: "Cancel"))
    }

    func testDoneJobWithoutPathsHidesOpenButton() throws {
        let queue = try makeIsolatedQueue()
        let job = PipelineJob(
            meetingTitle: "Sprint",
            appName: "Zoom",
            mixPath: URL(fileURLWithPath: "/tmp/mix.wav"),
            appPath: nil, micPath: nil, micDelay: 0,
        )
        queue.enqueue(job)
        queue.updateJobState(id: job.id, to: .done)

        let sut = try makeView(status: makeStatus(), pipelineQueue: queue)
        let body = try sut.inspect()
        XCTAssertThrowsError(try body.find(button: "Open"))
    }

    func testDoneJobWithNotionPageShowsOpenInNotion() throws {
        let queue = try makeIsolatedQueue()
        var job = PipelineJob(
            meetingTitle: "Sprint",
            appName: "Zoom",
            mixPath: URL(fileURLWithPath: "/tmp/mix.wav"),
            appPath: nil, micPath: nil, micDelay: 0,
        )
        job.recordNotionPage(
            NotionPageResult(pageID: "page-1", url: "https://www.notion.so/page-1"),
            databaseID: "database-1",
        )
        job.finishNotionExport(succeeded: true)
        queue.enqueue(job)
        queue.updateJobState(id: job.id, to: .done)

        var openedURL: URL?
        var quitCalled = false
        let sut = try makeView(
            status: makeStatus(),
            pipelineQueue: queue,
            onOpenProtocol: { openedURL = $0 },
            onQuit: { quitCalled = true },
            notionExportEnabled: true,
        )
        let body = try sut.inspect()

        XCTAssertNoThrow(try body.find(button: "Open in Notion"))
        XCTAssertThrowsError(try body.find(button: "Open"))
        try body.find(button: "Open in Notion").tap()
        XCTAssertEqual(openedURL, URL(string: "https://www.notion.so/page-1"))
        XCTAssertFalse(quitCalled)
    }

    func testOpenLastProtocolIsOfferedForACompletedJobWithoutNotion() throws {
        let dir = try makeTempDirectory(prefix: "menu_open_last_test")
        let markdown = dir.appendingPathComponent("protocol.md")
        try "# Protocol".write(to: markdown, atomically: true, encoding: .utf8)
        let queue = try makeIsolatedQueue()
        var job = PipelineJob(
            meetingTitle: "Sprint", appName: "Zoom", mixPath: URL(fileURLWithPath: "/tmp/mix.wav"),
            appPath: nil, micPath: nil, micDelay: 0,
        )
        job.protocolPath = markdown
        queue.enqueue(job)
        queue.updateJobState(id: job.id, to: .done)

        let sut = try makeView(status: makeStatus(), pipelineQueue: queue)
        XCTAssertNoThrow(try sut.inspect().find(button: "Open Last Notes"))
    }

    func testOpenLastProtocolInNotionCallsOpenCallbackWithoutQuitting() throws {
        let queue = try makeIsolatedQueue()
        var job = PipelineJob(
            meetingTitle: "Sprint",
            appName: "Zoom",
            mixPath: URL(fileURLWithPath: "/tmp/mix.wav"),
            appPath: nil, micPath: nil, micDelay: 0,
        )
        job.recordNotionPage(
            NotionPageResult(pageID: "page-1", url: "https://www.notion.so/page-1"),
            databaseID: "database-1",
        )
        job.finishNotionExport(succeeded: true)
        queue.enqueue(job)
        queue.updateJobState(id: job.id, to: .done)

        var openedURL: URL?
        var quitCalled = false
        let sut = try makeView(
            status: makeStatus(),
            pipelineQueue: queue,
            onOpenProtocol: { openedURL = $0 },
            onQuit: { quitCalled = true },
            notionExportEnabled: true,
        )
        try sut.inspect().find(button: "Open Last Notes in Notion").tap()

        XCTAssertEqual(openedURL, URL(string: "https://www.notion.so/page-1"))
        XCTAssertFalse(quitCalled)
    }

    func testOpenLastProtocolInNotionUsesTheDisplayedTargetAfterQueueChanges() throws {
        let queue = try makeIsolatedQueue()
        var displayedJob = PipelineJob(
            meetingTitle: "First",
            appName: "Zoom",
            mixPath: URL(fileURLWithPath: "/tmp/first.wav"),
            appPath: nil, micPath: nil, micDelay: 0,
        )
        displayedJob.recordNotionPage(
            NotionPageResult(pageID: "page-1", url: "https://www.notion.so/page-1"),
            databaseID: "database-1",
        )
        displayedJob.finishNotionExport(succeeded: true)
        queue.enqueue(displayedJob)
        queue.updateJobState(id: displayedJob.id, to: .done)

        var openedURL: URL?
        var quitCalled = false
        let sut = try makeView(
            status: makeStatus(),
            pipelineQueue: queue,
            onOpenProtocol: { openedURL = $0 },
            onQuit: { quitCalled = true },
            notionExportEnabled: true,
        )
        let displayedButton = try sut.inspect().find(button: "Open Last Notes in Notion")

        queue.removeJob(id: displayedJob.id)
        var newerJob = PipelineJob(
            meetingTitle: "Second",
            appName: "Zoom",
            mixPath: URL(fileURLWithPath: "/tmp/second.wav"),
            appPath: nil, micPath: nil, micDelay: 0,
        )
        newerJob.recordNotionPage(
            NotionPageResult(pageID: "page-2", url: "https://www.notion.so/page-2"),
            databaseID: "database-1",
        )
        queue.enqueue(newerJob)
        queue.updateJobState(id: newerJob.id, to: .done)

        try displayedButton.tap()
        XCTAssertEqual(openedURL, URL(string: "https://www.notion.so/page-1"))
        XCTAssertFalse(quitCalled)
    }

    func testFailedNotionJobRetryButtonRunsSavedExport() async throws {
        let dir = try makeTempDirectory(prefix: "menu_notion_retry_test")
        let markdown = dir.appendingPathComponent("protocol.md")
        try "# Meeting Protocol - Sprint".write(to: markdown, atomically: true, encoding: .utf8)
        let exporter = RetryNotionExporter()
        let configuration = NotionExportConfiguration(exporter: exporter, databaseID: "database-1")
        let configurationProvider: @MainActor () -> NotionExportResolution = { .ready(configuration) }
        let queue = PipelineQueue(
            engine: MockEngine(), diarizationFactory: { MockDiarization() },
            protocolGeneratorFactory: { MockProtocolGen() },
            outputDir: dir, logDir: dir,
            notionExportConfigurationProvider: configurationProvider,
        )
        var job = PipelineJob(
            meetingTitle: "Sprint", appName: "Zoom", mixPath: nil,
            appPath: nil, micPath: nil, micDelay: 0,
        )
        job.state = .done
        job.protocolPath = markdown
        job.beginNotionExport(speakerNames: [])
        job.recordNotionPage(
            NotionPageResult(pageID: "page-1", url: "https://www.notion.so/page-1"),
            databaseID: "database-1",
        )
        job.finishNotionExport(succeeded: false)
        queue.insertJobForTesting(job)

        let view = try makeView(status: makeStatus(), pipelineQueue: queue, notionExportEnabled: true)
        let button = try view.inspect().find(viewWithAccessibilityIdentifier: A11yID.jobNotionRetryButton(0)).button()
        XCTAssertFalse(button.isDisabled())
        try button.tap()

        for _ in 0 ..< 50 where queue.jobs.first?.notionExportStatus != .completed {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(queue.jobs.first?.notionExportStatus, .completed)
        let receivedPageIDs = await exporter.receivedPageIDs
        XCTAssertEqual(receivedPageIDs, ["page-1"])
    }

    /// The row is enabled from the job's recorded state alone. The backup path
    /// here does not exist, so a view that asked the file system would disable
    /// the row, and a view body must not do that: the output folder can be a
    /// network volume. The retry re-checks the file itself when it runs.
    func testFailedNotionJobRetryRowIsEnabledWithoutAskingTheFileSystem() throws {
        let queue = try makeIsolatedQueue()
        var job = PipelineJob(
            meetingTitle: "Sprint", appName: "Zoom", mixPath: nil,
            appPath: nil, micPath: nil, micDelay: 0,
        )
        job.state = .done
        job.protocolPath = URL(fileURLWithPath: "/nonexistent-volume/protocols/sprint.md")
        job.beginNotionExport(speakerNames: [])
        job.finishNotionExport(succeeded: false)
        queue.insertJobForTesting(job)

        let view = try makeView(pipelineQueue: queue, notionExportEnabled: true)
        let button = try view.inspect().find(viewWithAccessibilityIdentifier: A11yID.jobNotionRetryButton(0)).button()
        XCTAssertFalse(button.isDisabled())
    }

    func testFailedNotionJobWithoutBackupRetryRowIsDisabled() throws {
        let queue = try makeIsolatedQueue()
        var job = PipelineJob(
            meetingTitle: "Sprint", appName: "Zoom", mixPath: nil,
            appPath: nil, micPath: nil, micDelay: 0,
        )
        job.state = .done
        job.beginNotionExport(speakerNames: [])
        job.finishNotionExport(succeeded: false)
        queue.insertJobForTesting(job)

        let view = try makeView(pipelineQueue: queue, notionExportEnabled: true)
        let button = try view.inspect().find(viewWithAccessibilityIdentifier: A11yID.jobNotionRetryButton(0)).button()
        XCTAssertTrue(button.isDisabled())
    }

    func testDismissIsDisabledWhileNotionExportIsInProgress() throws {
        let queue = try makeIsolatedQueue()
        var job = PipelineJob(
            meetingTitle: "Exporting", appName: "Zoom", mixPath: nil,
            appPath: nil, micPath: nil, micDelay: 0,
        )
        job.state = .done
        job.beginNotionExport(speakerNames: [])
        queue.insertJobForTesting(job)

        let view = try makeView(pipelineQueue: queue, notionExportEnabled: true)
        XCTAssertTrue(try view.inspect().find(button: "Dismiss").isDisabled())
    }

    func testDoneJobWithNotionPageFallsBackToLocalFileWhenDisabled() throws {
        let queue = try makeIsolatedQueue()
        var job = PipelineJob(
            meetingTitle: "Sprint",
            appName: "Zoom",
            mixPath: URL(fileURLWithPath: "/tmp/mix.wav"),
            appPath: nil, micPath: nil, micDelay: 0,
        )
        let notes = try makeTempDirectory(prefix: "notes").appendingPathComponent("protocol.md")
        try Data("notes".utf8).write(to: notes)
        job.protocolPath = notes
        job.recordNotionPage(
            NotionPageResult(pageID: "page-1", url: "https://www.notion.so/page-1"),
            databaseID: "database-1",
        )
        queue.enqueue(job)
        queue.updateJobState(id: job.id, to: .done)

        let sut = try makeView(
            status: makeStatus(),
            pipelineQueue: queue,
            notionExportEnabled: false,
        )
        let body = try sut.inspect()

        XCTAssertNoThrow(try body.find(button: "Open"))
        XCTAssertThrowsError(try body.find(button: "Open in Notion"))
    }

    // MARK: - All state labels shown

    func testAllTranscriberStateLabelsRendered() throws {
        let states: [TranscriberState] = [
            .idle, .watching, .recording, .transcribing,
            .generatingProtocol, .protocolReady, .error,
        ]
        for state in states {
            let sut = try makeView(status: makeStatus(state: state))
            let body = try sut.inspect()
            XCTAssertNoThrow(
                try body.find(text: state.label),
                "State label '\(state.label)' not found for \(state)",
            )
        }
    }

    // MARK: - Multiple jobs

    func testMultipleJobsRendered() throws {
        let queue = try makeIsolatedQueue()
        let job1 = PipelineJob(
            meetingTitle: "Meeting 1",
            appName: "Teams",
            mixPath: URL(fileURLWithPath: "/tmp/mix1.wav"),
            appPath: nil, micPath: nil, micDelay: 0,
        )
        let job2 = PipelineJob(
            meetingTitle: "Meeting 2",
            appName: "Zoom",
            mixPath: URL(fileURLWithPath: "/tmp/mix2.wav"),
            appPath: nil, micPath: nil, micDelay: 0,
        )
        queue.enqueue(job1)
        queue.enqueue(job2)

        let sut = MenuBarView(
            status: makeStatus(),
            isWatching: false,
            pipelineQueue: queue,
            updateChecker: nil,
            onStartStop: {},
            onRecordApp: {},
            onRecordMicrophone: {},
            noMic: false,
            manualRecordingPendingOrActive: false,
            onStopManualRecording: nil,
            onOpenProtocol: { _ in },
            onOpenProtocolsFolder: {},
            onOpenSettings: {},
            onNameSpeakers: nil,
            onProcessFiles: {},
            onDismissJob: { _ in },
            onQuit: {},
        )
        let body = try sut.inspect()
        XCTAssertNoThrow(try body.find(text: "Meeting 1"))
        XCTAssertNoThrow(try body.find(text: "Meeting 2"))
    }
}
