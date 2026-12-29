@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline
import XCTest

/// A launch that finds the data of an earlier install and no preferences, as a
/// cleaner app or a restore of the data alone leaves it. What the user once chose
/// is unknown then, so nothing may go to a provider.
///
/// The steps are those of a real launch in its order: `AppLauncher.main()`,
/// `AppState`'s settings, the queue's restore. All of it on a temporary folder
/// and on defaults in memory.
@MainActor
// swiftlint:disable:next attributes balanced_xctest_lifecycle
final class SettingsGoneLaunchTests: XCTestCase {
    private var dataDir = URL(fileURLWithPath: "/")
    private let defaults = InMemoryDefaults()

    override func setUp() async throws {
        try await super.setUp()
        dataDir = try makeTempDirectory(prefix: "settings-gone")
    }

    /// Two days old, so with the default settings the launch would accept the
    /// automatic names, delete the speaker data and send the transcript.
    func testAMeetingWaitingForNamesWaitsOn() throws {
        try saveMeetingWaitingForNames()
        let notifier = RecordingNotifier()

        let pipeline = launch(notifier: notifier)

        XCTAssertEqual(pipeline.queue.jobs.map(\.state), [.speakerNamingPending])
        XCTAssertNotNil(try SpeakerNamingStore(outputDir: outputDir).load(slug: "standup"))
        XCTAssertNil(pipeline.makeProtocolGenerator())
        XCTAssertEqual(notifier.calls.map(\.title), [])
    }

    /// The welcome window was closed at once. That chooses no wait, so the day the
    /// default gives counts from the first launch.
    func testItStillWaitsAtTheNextLaunchWithinTheDay() throws {
        try saveMeetingWaitingForNames()
        _ = launch(at: Date().addingTimeInterval(-86400 + 60))
        defaults.removeObject(forKey: FirstStartWindow.pendingKey)

        XCTAssertEqual(launch().queue.jobs.map(\.state), [.speakerNamingPending])
        XCTAssertNotNil(try SpeakerNamingStore(outputDir: outputDir).load(slug: "standup"))
    }

    /// The window is still open, as for somebody who always quits with it open: a
    /// waiting meeting holds the queue, so the wait has to end all the same.
    func testAfterTheDayTheMeetingFinishesWithoutAProvider() throws {
        let transcript = try saveMeetingWaitingForNames()
        _ = launchSettings(at: Date().addingTimeInterval(-86400 - 60))
        let notifier = RecordingNotifier()

        let pipeline = launch(notifier: notifier)

        // Read right after the restore: with a provider the job would be in
        // `.generatingProtocol` now, its text on the way.
        XCTAssertEqual(pipeline.queue.jobs.map(\.state), [.done])
        XCTAssertEqual(notifier.calls.map(\.title), ["Transcript Saved"])
        XCTAssertEqual(try String(contentsOf: transcript, encoding: .utf8), "[00:00] Speaker A: Hello.")
    }

    /// The clock was ahead at the first launch and is right again: by a little, which
    /// must not end the wait at once, or by more than the wait, which must not hold
    /// the meeting until then.
    func testAFirstLaunchInTheFutureCountsOnlyWithinTheDay() throws {
        try saveMeetingWaitingForNames()
        _ = launchSettings(at: Date().addingTimeInterval(86400 - 60))
        XCTAssertEqual(launch().queue.jobs.map(\.state), [.speakerNamingPending])

        defaults.set(Date().addingTimeInterval(86400 + 60), forKey: AppSettings.newInstallSinceKey)
        XCTAssertEqual(launch().queue.jobs.map(\.state), [.done])
    }

    /// Updated from a build that did not store when it was new.
    func testForAnExistingUserTheWaitCountsAsBefore() throws {
        try saveMeetingWaitingForNames()
        defaults.set("none", forKey: "protocolProvider")

        let queue = launch().queue
        XCTAssertEqual(queue.jobs.map(\.state), [.done])
        XCTAssertEqual(queue.jobsWithRetryableMeetingNotes.map(\.id), [], "None was chosen, so no notes are owed")
        XCTAssertNil(defaults.object(forKey: AppSettings.newInstallSinceKey))
    }

    /// The provider was stored by a version this one is older than. The launch accepts
    /// the automatic names and would send the transcript right away. The notes stay on
    /// offer instead, also at the next launch, until a provider is chosen.
    func testAnUnknownProviderSendsNothingAndTheNotesStayOnOffer() async throws {
        try saveMeetingWaitingForNames()
        defaults.set("providerOfALaterVersion", forKey: "protocolProvider")
        let notifier = RecordingNotifier()

        var pipeline = launch(notifier: notifier)
        await waitFor(pipeline.queue.jobs.first?.state == .done)

        XCTAssertEqual(pipeline.queue.jobs.first?.notesFailure, .noProvider)
        let body = "\"Standup\": No meeting notes provider is available. The transcript is saved. Choose one in Settings → Meeting Notes, then retry."
        XCTAssertEqual(notifier.calls.map(\.body), [body])
        XCTAssertEqual(notifier.calls.map(\.title), ["Meeting Notes Failed"])
        XCTAssertEqual(defaults.string(forKey: "protocolProvider"), "providerOfALaterVersion")

        await pipeline.queue.awaitSnapshotFlush()
        pipeline = launch()
        let id = try XCTUnwrap(pipeline.queue.jobsWithRetryableMeetingNotes.first?.id)
        XCTAssertFalse(pipeline.queue.retryMeetingNotes(id: id), "there is still no provider")
        pipeline.settings.protocolProvider = .openAICompatible
        XCTAssertTrue(pipeline.queue.retryMeetingNotes(id: id))
        await waitFor(pipeline.queue.jobs.first?.state == .done)
    }

    /// Its speakers cannot be named, so the job finishes without asking for notes.
    func testAnUnknownProviderIsTheReasonAlsoWhenTheSpeakerDataIsGone() async throws {
        for (provider, failure) in [("providerOfALaterVersion", MeetingNotesFailure.noProvider), ("openAICompatible", .other)] {
            defaults.set(provider, forKey: "protocolProvider")
            try saveMeetingWaitingForNames()
            _ = try write("{}", to: "recordings/standup_naming.json")

            let queue = launch().queue
            XCTAssertEqual(queue.jobs.map(\.notesFailure), [failure], provider)
            await queue.awaitSnapshotFlush()
        }
    }

    /// Meeting notes the user had asked for before the preferences went. The job runs
    /// once something the user does builds the queue, and stays on offer after it.
    func testNotesThatWereQueuedAreNotMadeAndStayOnOffer() async throws {
        let transcript = try write("[00:00] Speaker A: Hello.", to: "standup.txt")
        var job = job(transcript: transcript)
        job.generatesNotesOnly = true
        try saveQueue([job])

        let pipeline = launch()
        pipeline.ensureQueue()

        await waitFor(pipeline.queue.jobs.first?.state.isTerminal == true)
        let finished = try XCTUnwrap(pipeline.queue.jobs.first)
        XCTAssertEqual(finished.notesFailure, .noProvider, "a provider was asked")
        XCTAssertTrue(finished.hasRetryableMeetingNotes)
    }

    func testTheWelcomeWindowOpens() {
        _ = launchSettings()
        XCTAssertTrue(FirstStartWindow(defaults: defaults) {}.opensAtLaunch)
    }

    /// The settings are still under the identifier from before the rename, as on an
    /// update from such a build. The first step of the launch must not store "none"
    /// where the second one carries the user's provider to.
    func testAProviderUnderTheOldIdentifierIsKept() throws {
        let name = "SettingsGone-old-\(UUID().uuidString)"
        addTeardownBlock { DefaultsSuite.remove(name) }
        try XCTUnwrap(DefaultsSuite.open(name)).set("openAICompatible", forKey: "protocolProvider")

        XCTAssertEqual(launchSettings(oldDomain: DefaultsSuite.domain(name)).protocolProvider, .openAICompatible)
        XCTAssertFalse(FirstStartWindow(defaults: defaults) {}.opensAtLaunch)
    }

    // MARK: - The launch

    private var outputDir: URL {
        dataDir.appendingPathComponent("output", isDirectory: true)
    }

    private func launchSettings(oldDomain: String? = nil, at time: Date = Date()) -> AppSettings {
        let oldDomain = oldDomain ?? DefaultsSuite.domain("SettingsGone-none-\(UUID().uuidString)")
        _ = FirstLaunch.takeOver(
            traces: InstallTraces.ofThisApp(
                bundleID: "app.meetingtranscriber", preferences: { [defaults] _ in defaults.stored },
                legacyDomain: { _ in oldDomain },
            ),
            defaults: defaults, preferredLanguages: ["en-US"], now: time,
        ) { .clean }
        LegacyDefaultsMigration.run(into: defaults, legacyDomain: oldDomain)
        let settings = AppSettings(defaults: defaults, keychain: StandInKeychain().access, defaultOutputDir: outputDir)
        // So that a failing run reaches neither the installed CLI nor a server.
        #if !APPSTORE
            settings.claudeBin = "/usr/bin/false"
        #endif
        settings.openAIEndpoint = "http://127.0.0.1:9/v1/chat/completions"
        return settings
    }

    private func launch(
        notifier: RecordingNotifier = RecordingNotifier(), at time: Date = Date(),
    ) -> PipelineController {
        let pipeline = PipelineController(
            settings: launchSettings(at: time), notifier: notifier,
            queueEnvironment: IsolatedQueueEnvironment.make(logDir: dataDir),
        )
        let engine = MockEngine()
        pipeline.activate { engine }
        pipeline.restoreSavedJobsAtLaunch()
        return pipeline
    }

    // MARK: - What the earlier install left

    /// Its transcript.
    @discardableResult
    private func saveMeetingWaitingForNames() throws -> URL {
        let transcript = try write("[00:00] Speaker A: Hello.", to: "standup.txt")
        var job = job(transcript: transcript)
        job.state = .speakerNamingPending
        job.namingSlug = "standup"
        try saveQueue([job], waitingFor: 2 * 86400)
        try SpeakerNamingStore(outputDir: outputDir).save(
            PipelineQueue.SpeakerNamingData(
                jobID: job.id, meetingTitle: "Standup", mapping: [:], speakingTimes: [:], embeddings: [:],
                audioPath: nil, segments: [], participants: [], isDualSource: false,
            ),
            slug: "standup",
        )
        return transcript
    }

    private func write(_ text: String, to name: String) throws -> URL {
        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
        let url = outputDir.appendingPathComponent(name)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func job(transcript: URL) -> PipelineJob {
        var job = PipelineJob(
            meetingTitle: "Standup", appName: "Teams", mixPath: nil, appPath: nil, micPath: nil, micDelay: 0,
        )
        job.transcriptPath = transcript
        return job
    }

    private func saveQueue(_ jobs: [PipelineJob], waitingFor age: TimeInterval = 0) throws {
        let since = Date().addingTimeInterval(-age)
        let jobs = jobs.map { job in
            var job = job
            job.namingStartedAt = since
            return job
        }
        try JSONEncoder().encode(jobs).write(to: dataDir.appendingPathComponent(PipelineSnapshot.snapshotFilename))
    }
}
