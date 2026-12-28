@testable import Audio
import AudioTapLib
@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline
import XCTest

/// Record-only mode says that nothing is transcribed or sent. That holds for a
/// recording a quit, a crash or a failed write left in staging as well: the
/// next launch puts it into the output folder instead of making a job of it.
@MainActor
// swiftlint:disable:next attributes balanced_xctest_lifecycle
final class RecordOnlyRecoveryTests: XCTestCase {
    private let stem = "20260311_140000"
    // swiftlint:disable implicitly_unwrapped_optional
    private var staging: URL!
    private var output: URL!
    private var logDir: URL!
    // swiftlint:enable implicitly_unwrapped_optional
    private let notifier = RecordingNotifier()

    override func setUp() async throws {
        try await super.setUp()
        staging = try makeTempDirectory(prefix: "record_only_recovery_staging")
        output = try makeTempDirectory(prefix: "record_only_recovery_output")
        logDir = try makeTempDirectory(prefix: "record_only_recovery_log")
    }

    private func makeQueue(recordOnlyIsOn: Bool, to folder: URL? = nil) -> PipelineQueue {
        let queue = PipelineQueue(logDir: logDir, stagingDir: staging, inFlightRuns: InFlightRunRegistry())
        let destination = RecordOnlyDestination.unscoped(folder ?? output)
        queue.recordOnlyRecovery = RecordOnlyRecovery(
            isOn: { recordOnlyIsOn }, destination: { destination }, notifier: notifier,
        )
        return queue
    }

    private func names(in folder: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
    }

    /// A finished recording of two seconds whose job or write was lost.
    @discardableResult
    private func stage(madeInRecordOnlyMode recordOnly: Bool, withSidecar: Bool = true) throws -> URL {
        let tracks = try [RecordingFileSuffix.mix, RecordingFileSuffix.app, RecordingFileSuffix.mic].map { suffix in
            let url = staging.appendingPathComponent(stem + suffix)
            try AudioMixer.saveWAV(samples: [Float](repeating: 0.1, count: 32000), sampleRate: 16000, url: url)
            return url
        }
        guard withSidecar else { return tracks[0] }
        let startedAt = Date(timeIntervalSince1970: 1_797_000_000)
        RecordingContext(
            title: MeetingTitle(text: "Weekly Sync", origin: .meeting), appName: "Microsoft Teams", trigger: .auto,
            participants: ["Speaker A", "Speaker B"], recordOnly: recordOnly,
        ).writeSidecar(for: RecordingResult(
            mixPath: tracks[0], appPath: tracks[1], micPath: tracks[2], micDelay: 0.25,
            recordingStartDate: startedAt, recordingStopDate: startedAt.addingTimeInterval(2),
            micMuteIntervals: [MicMuteInterval(start: 0, end: 1)],
        ))
        return tracks[0]
    }

    private func deliveredSidecar() throws -> RecordingSidecar {
        try XCTUnwrap(RecordingSidecar.read(fromDirectory: output, basename: stem))
    }

    // MARK: - Which way it goes

    /// Whichever of the two says record-only wins: in doubt nothing is sent.
    func testARecoveredRecordingIsDeliveredAsRecordOnly() async throws {
        for (madeInTheMode, isOnNow) in [(true, true), (true, false), (false, true)] {
            try stage(madeInRecordOnlyMode: madeInTheMode)
            let queue = makeQueue(recordOnlyIsOn: isOnNow)

            await queue.recoverOrphanedRecordings(recordingsDir: staging)

            let label = "made in the mode: \(madeInTheMode), on now: \(isOnNow)"
            XCTAssertTrue(queue.jobs.isEmpty, label)
            XCTAssertEqual(try names(in: staging), [], label)
            XCTAssertEqual(
                try names(in: output), ["\(stem)_app.wav", "\(stem)_meta.json", "\(stem)_mic.wav", "\(stem)_mix.wav"], label,
            )
            let sidecar = try deliveredSidecar()
            XCTAssertEqual(sidecar.title, "Weekly Sync")
            XCTAssertEqual(sidecar.titleOrigin, .meeting)
            XCTAssertEqual(sidecar.appName, "Microsoft Teams")
            XCTAssertEqual(sidecar.participants, ["Speaker A", "Speaker B"])
            XCTAssertEqual(sidecar.trigger, .auto)
            XCTAssertEqual(sidecar.micDelaySeconds, 0.25)
            XCTAssertEqual(sidecar.micMuteIntervals, [MicMuteInterval(start: 0, end: 1)])
            XCTAssertEqual(sidecar.startedAt, Date(timeIntervalSince1970: 1_797_000_000))
            XCTAssertEqual(sidecar.stoppedAt, Date(timeIntervalSince1970: 1_797_000_002))
            XCTAssertNil(sidecar.recordOnly, "the field is for staging only")
            output = try makeTempDirectory(prefix: "record_only_recovery_output")
        }
        XCTAssertTrue(notifier.calls.isEmpty)
    }

    func testARecordingMadeWithoutTheModeIsProcessedAsBefore() async throws {
        try stage(madeInRecordOnlyMode: false)
        let queue = makeQueue(recordOnlyIsOn: false)

        await queue.recoverOrphanedRecordings(recordingsDir: staging)

        XCTAssertEqual(queue.jobs.map(\.meetingTitle), ["Weekly Sync"])
        XCTAssertEqual(try names(in: output), [])
    }

    /// The mode at the start reaches the recovery of a recording the process
    /// died in, through the in-progress marker.
    func testACrashedRecordOnlyRecordingIsNotProcessed() async throws {
        try makeCrashedRecording(stem: stem, in: staging)
        InProgressRecording(startedAt: Date(), context: RecordingContext(
            title: MeetingTitle(text: "Weekly Sync", origin: .meeting), appName: "Microsoft Teams", trigger: .manual, recordOnly: true,
        ), micDelaySeconds: nil).write(to: DualSourceRecorder.inProgressMarker(stem: stem, in: staging))
        var mutes = MicMuteTimeline()
        mutes.setMuted(true)
        MicMuteLog.write(mutes, stem: stem, in: staging)
        let queue = makeQueue(recordOnlyIsOn: false)

        await StagingRecoveryGate.recover(in: staging, seeding: queue.processedLedger)
        await queue.recoverOrphanedRecordings(recordingsDir: staging)

        XCTAssertTrue(queue.jobs.isEmpty)
        XCTAssertEqual(try deliveredSidecar().trigger, .manual)
        XCTAssertEqual(try deliveredSidecar().micMuteIntervals, [MicMuteInterval(start: 0, end: 1)])
        XCTAssertEqual(try names(in: staging), [], "nothing else would take these away")
    }

    /// A consumer drops a very short automatic recording and keeps a short
    /// manual one, so an unknown start is said to be unknown.
    func testARecordingNothingIsKnownAboutSaysSo() async throws {
        try stage(madeInRecordOnlyMode: true, withSidecar: false)

        await makeQueue(recordOnlyIsOn: true).recoverOrphanedRecordings(recordingsDir: staging)

        let sidecar = try deliveredSidecar()
        XCTAssertNil(sidecar.trigger)
        XCTAssertEqual(sidecar.title, "Recovered Recording (\(stem))")
        XCTAssertEqual(sidecar.titleOrigin, .placeholder)
        XCTAssertEqual(sidecar.appName, "Unknown")
        let start = DateComponents(calendar: Calendar(identifier: .gregorian), year: 2026, month: 3, day: 11, hour: 14).date
        XCTAssertEqual(sidecar.startedAt, start)
        XCTAssertEqual(sidecar.stoppedAt.timeIntervalSince(sidecar.startedAt), 2)
        let json = try String(contentsOf: output.appendingPathComponent(stem + RecordingSidecar.filenameSuffix), encoding: .utf8)
        XCTAssertFalse(json.contains("\"trigger\""), json)
    }

    // MARK: - When it cannot be delivered

    /// It stays where it is, and the next recovery delivers it.
    func testADeliveryThatFailsIsReportedAndTriedAgain() async throws {
        try stage(madeInRecordOnlyMode: true)
        let before = try names(in: staging)
        let queue = makeQueue(recordOnlyIsOn: true, to: URL(fileURLWithPath: "/dev/null/cannot-write"))

        await queue.recoverOrphanedRecordings(recordingsDir: staging)

        XCTAssertTrue(queue.jobs.isEmpty)
        XCTAssertEqual(try names(in: staging), before)
        XCTAssertEqual(notifier.calls.map(\.title), ["Record-only output failed"])

        await makeQueue(recordOnlyIsOn: false).recoverOrphanedRecordings(recordingsDir: staging)
        XCTAssertEqual(try names(in: staging), [])
        XCTAssertEqual(try deliveredSidecar().title, "Weekly Sync")
    }

    func testAQueueWithoutAnOutputFolderLeavesItAlone() async throws {
        try stage(madeInRecordOnlyMode: true)
        let before = try names(in: staging)
        let queue = PipelineQueue(logDir: logDir, stagingDir: staging)

        await queue.recoverOrphanedRecordings(recordingsDir: staging)

        XCTAssertTrue(queue.jobs.isEmpty)
        XCTAssertEqual(try names(in: staging), before)
    }

    // MARK: - After a day

    /// A folder that was not there on Friday, and a start on Monday.
    func testARecordingMadeInTheModeIsDeliveredHoweverOldItIs() async throws {
        try makeOld(stage(madeInRecordOnlyMode: true))

        await makeQueue(recordOnlyIsOn: false).recoverOrphanedRecordings(recordingsDir: staging)

        XCTAssertEqual(try deliveredSidecar().title, "Weekly Sync")
        XCTAssertEqual(try names(in: staging), [])
    }

    /// The limit stays for every other one, whatever the mode is now.
    func testAnOldRecordingNotMadeInTheModeStaysInStaging() async throws {
        try makeOld(stage(madeInRecordOnlyMode: false))
        let before = try names(in: staging)

        for isOnNow in [true, false] {
            let queue = makeQueue(recordOnlyIsOn: isOnNow)
            await queue.recoverOrphanedRecordings(recordingsDir: staging)
            XCTAssertTrue(queue.jobs.isEmpty)
        }

        XCTAssertEqual(try names(in: staging), before)
    }

    private func makeOld(_ mix: URL) throws {
        try FileManager.default.setAttributes(
            [.creationDate: Date(timeIntervalSinceNow: -3 * 86400)], ofItemAtPath: mix.path,
        )
    }

    /// The notification promises another try only where there will be one.
    func testAFailedDeliverySaysHowLongItIsTriedAgain() async throws {
        for (madeInTheMode, promise) in [(true, "tries again after its next launch"), (false, "within 24 hours of the recording")] {
            try stage(madeInRecordOnlyMode: madeInTheMode)

            await makeQueue(recordOnlyIsOn: true, to: URL(fileURLWithPath: "/dev/null/cannot-write"))
                .recoverOrphanedRecordings(recordingsDir: staging)

            let body = try XCTUnwrap(notifier.calls.last?.body)
            XCTAssertTrue(body.contains(promise), body)
        }
    }

    // MARK: - Once only

    private func makeLoop(
        queue: PipelineQueue, recorder: MockRecorder, mix: URL, transfer: @escaping RecordOnlyWrite.Transfer,
    ) -> WatchLoop {
        recorder.mixPath = mix
        let destination = RecordOnlyDestination.unscoped(output)
        let loop = WatchLoop(
            detector: makeSilentDetector(), recorderFactory: { recorder }, pipelineQueue: queue,
            recordOnly: { true }, recordOnlyDestination: { destination },
            recordOnlyFileTransfer: transfer, notifier: notifier,
        )
        loop.permissionChecker = { .allHealthy }
        return loop
    }

    /// The mix is there a moment before the stop can claim it, and a queue
    /// built just then has taken it. That delivery writes it, so the stop does
    /// not, and leaves what the delivery needs if it fails: the sidecar that
    /// says record-only.
    func testAStopLeavesARecordingToTheRecoveryThatHasIt() async throws {
        let queue = makeQueue(recordOnlyIsOn: true)
        let mix = try stage(madeInRecordOnlyMode: false)
        let before = try names(in: staging)
        XCTAssertEqual(queue.inFlightRuns.begin(jobID: UUID(), mixPath: mix), .claimed)
        let loop = makeLoop(queue: queue, recorder: MockRecorder(), mix: mix, transfer: RecordOnlyWrite.linkOrCopy)

        try await loop.startManualRecording(pid: 42, appName: "Safari", title: "Standup")
        await loop.stopManualRecording()

        XCTAssertEqual(try names(in: output), [])
        XCTAssertEqual(try names(in: staging), before)
        XCTAssertEqual(RecordingSidecar.recorded(besideMix: mix)?.recordOnly, true)
        XCTAssertTrue(notifier.calls.isEmpty)
        XCTAssertTrue(queue.inFlightRuns.isInFlight(mixPath: mix), "the claim is the other one's to release")
    }

    /// The write of a stop is still running, and the first import builds a
    /// queue whose recovery scans staging.
    func testARunningRecordOnlyWriteIsNotTakenForALostRecording() async throws {
        let queue = makeQueue(recordOnlyIsOn: true)
        let mix = try stage(madeInRecordOnlyMode: false)
        let runs = queue.inFlightRuns
        let seen = SeenDuringTheWrite()
        let recorder = MockRecorder()
        let loop = makeLoop(queue: queue, recorder: recorder, mix: mix) { _, _ in
            // The write is off the main actor, which waits for it.
            DispatchQueue.main.sync {
                MainActor.assumeIsolated {
                    seen.claimed = runs.isInFlight(mixPath: mix)
                    seen.staged = RecordingSidecar.recorded(besideMix: mix)?.recordOnly == true
                }
            }
            throw CocoaError(.fileWriteOutOfSpace)
        }

        try await loop.startManualRecording(pid: 42, appName: "Safari", title: "Standup")
        await loop.stopManualRecording()

        XCTAssertTrue(seen.claimed)
        XCTAssertTrue(seen.staged, "a process that ends now would have the recording processed")
        XCTAssertFalse(runs.isInFlight(mixPath: mix), "a claim that stays keeps the recording from ever being recovered")
        XCTAssertEqual(recorder.contexts.map(\.recordOnly), [true])
    }

    @MainActor
    private final class SeenDuringTheWrite {
        var claimed = false
        var staged = false
    }

    func testARecordingSomebodyElseIsWritingIsLeftToThem() async throws {
        let mix = try stage(madeInRecordOnlyMode: true)
        let queue = makeQueue(recordOnlyIsOn: true)
        let scanned = await queue.scanForOrphanedRecordings(recordingsDir: staging)
        XCTAssertEqual(queue.inFlightRuns.begin(jobID: UUID(), mixPath: mix), .claimed)

        await queue.deliverRecordOnly(scanned)

        XCTAssertEqual(try names(in: output), [])
    }

    /// The delivery can be over before the stop gets to its claim. The mix is
    /// gone then, which is no failed output.
    func testAStopWhoseRecordingIsAlreadyDeliveredReportsNoFailure() async throws {
        let queue = makeQueue(recordOnlyIsOn: true)
        let mix = try stage(madeInRecordOnlyMode: true)
        await queue.recoverOrphanedRecordings(recordingsDir: staging)
        let delivered = try names(in: output)
        XCTAssertTrue(delivered.contains(mix.lastPathComponent), "test premise: the recovery delivered it")
        let loop = makeLoop(queue: queue, recorder: MockRecorder(), mix: mix, transfer: RecordOnlyWrite.linkOrCopy)

        try await loop.startManualRecording(pid: 42, appName: "Safari", title: "Standup")
        await loop.stopManualRecording()

        XCTAssertTrue(notifier.calls.isEmpty, "\(notifier.calls.map(\.title))")
        XCTAssertNil(loop.lastError)
        XCTAssertEqual(try names(in: output), delivered)
        XCTAssertEqual(try names(in: staging), [])
    }

    /// The scan found it, and the write that was running then has ended since.
    func testARecordingThatIsGoneSinceTheScanGetsNoJob() async throws {
        let mix = try stage(madeInRecordOnlyMode: false)
        let queue = makeQueue(recordOnlyIsOn: false)
        let scanned = await queue.scanForOrphanedRecordings(recordingsDir: staging)
        try FileManager.default.moveItem(at: mix, to: output.appendingPathComponent(mix.lastPathComponent))

        queue.adoptOrphanedRecordings(scanned)

        XCTAssertTrue(queue.jobs.isEmpty)
    }

    /// The same while an earlier one of the batch was being written. That is no
    /// failed output.
    func testARecordingThatIsGoneBeforeItsTurnIsNotReportedAsFailed() async throws {
        let mix = try stage(madeInRecordOnlyMode: true)
        let queue = makeQueue(recordOnlyIsOn: true)
        let scanned = await queue.scanForOrphanedRecordings(recordingsDir: staging)
        try FileManager.default.removeItem(at: mix)

        await queue.deliverRecordOnly(scanned)

        XCTAssertEqual(notifier.calls.map(\.title), [])
    }

    /// Delivered, and the staging mix cannot be removed: not written again.
    func testADeliveredRecordingThatStaysInStagingIsNotDeliveredAgain() async throws {
        try stage(madeInRecordOnlyMode: true)
        let staging = try XCTUnwrap(staging)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: staging.path)
        addTeardownBlock {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: staging.path)
        }

        await makeQueue(recordOnlyIsOn: true).recoverOrphanedRecordings(recordingsDir: staging)
        await makeQueue(recordOnlyIsOn: true).recoverOrphanedRecordings(recordingsDir: staging)

        XCTAssertEqual(try names(in: output).filter { $0.hasSuffix("_mix.wav") }, ["\(stem)_mix.wav"])
    }

    /// Two recoveries, or one and the write of a stop, can hold the same find.
    /// The first to write it could not remove the staging mix, so that it is
    /// still there says nothing to the second.
    func testTwoRecoveriesThatHoldTheSameFindWriteItOnce() async throws {
        try stage(madeInRecordOnlyMode: true)
        let (first, second) = (makeQueue(recordOnlyIsOn: true), makeQueue(recordOnlyIsOn: true))
        let find = await first.scanForOrphanedRecordings(recordingsDir: staging)
        XCTAssertEqual(find.count, 1, "test premise")
        let staging = try XCTUnwrap(staging)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: staging.path)
        addTeardownBlock {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: staging.path)
        }

        await first.deliverRecordOnly(find)
        await second.deliverRecordOnly(find)

        XCTAssertTrue(try names(in: staging).contains("\(stem)_mix.wav"), "test premise")
        XCTAssertEqual(try names(in: output).filter { $0.hasSuffix("_mix.wav") }, ["\(stem)_mix.wav"])
    }

    // MARK: - Recordings a job left in staging

    /// A job could not move its recording, and is gone with the saved queue. The
    /// recording is on the list of the ones to move and, unlike after a job that
    /// ended, not marked processed, so the scan finds it too. It arrives once.
    func testARecordingOnTheListOfLeftoversIsMovedAndNotDelivered() async throws {
        let mix = try stage(madeInRecordOnlyMode: true)
        let (app, mic) = try (staged(RecordingFileSuffix.app), staged(RecordingFileSuffix.mic))
        let queue = makeQueue(recordOnlyIsOn: true)
        queue.stagingLeftovers.replaceEntries(naming: [mix], with: StagingLeftover(
            stem: "20260311_1400_weekly_sync", mix: mix, app: app, mic: mic, output: nil,
        ))
        let before = try names(in: staging)

        await queue.recoverOrphanedRecordings(recordingsDir: staging)

        XCTAssertEqual(try names(in: output), [])
        XCTAssertEqual(try names(in: staging), before)
        XCTAssertTrue(queue.jobs.isEmpty)

        let output = try XCTUnwrap(output)
        queue.moveRecordingsLeftInStaging(to: { LeftoverDestination(root: output, mustExist: true) }, report: { _ in })
        await queue.lastLeftoverMove?.value
        await queue.recoverOrphanedRecordings(recordingsDir: staging)

        XCTAssertEqual(
            try names(in: output.appendingPathComponent("recordings")).filter { $0.hasSuffix(".wav") },
            ["_app.wav", "_mic.wav", "_mix.wav"].map { "20260311_1400_weekly_sync" + $0 },
        )
        XCTAssertEqual(try names(in: output), ["recordings"])
        XCTAssertEqual(queue.stagingLeftovers.load(), [])
        XCTAssertEqual(notifier.calls.map(\.title), [])
    }

    /// The move passes by an entry whose name leads out of the folder, so
    /// leaving the recording to it would leave it in staging for good.
    func testARecordingTheMoveWouldNotTakeIsDelivered() async throws {
        let mix = try stage(madeInRecordOnlyMode: true)
        let queue = makeQueue(recordOnlyIsOn: true)
        queue.stagingLeftovers.replaceEntries(naming: [mix], with: StagingLeftover(
            stem: "../elsewhere", mix: mix, app: nil, mic: nil, output: nil,
        ))

        await queue.recoverOrphanedRecordings(recordingsDir: staging)

        XCTAssertTrue(try names(in: output).contains(mix.lastPathComponent))
    }

    /// A delivery whose staging mix cannot be removed is done: a move would put
    /// a second copy into the output folder.
    func testADeliveredRecordingThatStaysInStagingIsNotListed() async throws {
        try stage(madeInRecordOnlyMode: true)
        let staging = try XCTUnwrap(staging)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: staging.path)
        addTeardownBlock {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: staging.path)
        }
        let queue = makeQueue(recordOnlyIsOn: true)

        await queue.recoverOrphanedRecordings(recordingsDir: staging)

        XCTAssertTrue(try names(in: staging).contains("\(stem)_mix.wav"), "test premise")
        XCTAssertEqual(queue.stagingLeftovers.load(), [])
    }

    /// The scan of a replaced queue hands its finds on, record-only ones too.
    func testAReplacedQueuesFindIsDeliveredOnce() async throws {
        let mix = try stage(madeInRecordOnlyMode: true)
        let (replaced, active) = (makeQueue(recordOnlyIsOn: false), makeQueue(recordOnlyIsOn: false))
        replaced.retire(handingOverTo: active)

        await replaced.recoverOrphanedRecordings(recordingsDir: staging)
        XCTAssertTrue(try names(in: output).contains(mix.lastPathComponent), "left for the next recovery")
        await active.recoverOrphanedRecordings(recordingsDir: staging)

        XCTAssertEqual(try names(in: output).filter { $0.hasSuffix("_mix.wav") }, [mix.lastPathComponent])
        XCTAssertTrue(replaced.jobs.isEmpty && active.jobs.isEmpty)
    }

    /// Looking for the output folder can take as long as a share needs to
    /// mount, and a queue built meanwhile must not take the recording.
    func testARecordingIsClaimedWhileItsFolderIsLookedFor() async throws {
        let queue = makeQueue(recordOnlyIsOn: true)
        let mix = try stage(madeInRecordOnlyMode: false)
        let staging = try XCTUnwrap(staging)
        let destination = RecordOnlyDestination.unscoped(output)
        let recorder = MockRecorder()
        recorder.mixPath = mix
        let loop = WatchLoop(
            detector: makeSilentDetector(), recorderFactory: { recorder }, pipelineQueue: queue,
            recordOnly: { true },
            recordOnlyDestination: {
                await queue.recoverOrphanedRecordings(recordingsDir: staging)
                return destination
            },
            notifier: notifier,
        )
        loop.permissionChecker = { .allHealthy }

        try await loop.startManualRecording(pid: 42, appName: "Safari", title: "Standup")
        await loop.stopManualRecording()

        XCTAssertEqual(try names(in: output).filter { $0.hasSuffix("_mix.wav") }, [mix.lastPathComponent])
        XCTAssertEqual(notifier.calls.map(\.title), [])
    }

    private func staged(_ suffix: String) throws -> URL {
        try XCTUnwrap(staging).appendingPathComponent(stem + suffix)
    }

    // MARK: - Wiring

    /// The queue the app builds knows the mode and the output folder.
    func testTheAppsQueueDeliversIntoTheOutputFolder() async throws {
        var environment = IsolatedQueueEnvironment.make(logDir: logDir)
        environment.stagingDir = staging
        environment.recoverStagedRecordings = PipelineController.QueueEnvironment.production.recoverStagedRecordings
        // With no ledger the first recovery takes every mix there for an old one.
        ProcessedRecordingsLedger(logDir: logDir).markProcessed(mixPath: output)
        try stage(madeInRecordOnlyMode: false)
        let settings = try AppSettings(defaults: InMemoryDefaults(), defaultOutputDir: makeTempDirectory(prefix: "record_only_default"))
        settings.recordOnly = true
        settings.setCustomOutputDir(output)
        let controller = PipelineController(settings: settings, notifier: notifier, queueEnvironment: environment)
        let engine = MockEngine()
        controller.activate { engine }

        controller.rebuild()

        let sidecar = output.appendingPathComponent("recordings/\(stem)\(RecordingSidecar.filenameSuffix)")
        await waitFor({ FileManager.default.fileExists(atPath: sidecar.path) }, timeout: .seconds(10))
        XCTAssertEqual(RecordingSidecar.read(from: sidecar)?.title, "Weekly Sync")
        XCTAssertTrue(controller.queue.jobs.isEmpty)
    }

    /// A chosen folder that is away: the recording goes to the default one, as
    /// after a stop, and the user is told.
    func testTheAppsQueueSaysWhenTheOutputFolderIsAway() async throws {
        var environment = IsolatedQueueEnvironment.make(logDir: logDir)
        environment.stagingDir = staging
        try stage(madeInRecordOnlyMode: true)
        let standIn = try makeTempDirectory(prefix: "record_only_default")
        let settings = AppSettings(defaults: InMemoryDefaults(), defaultOutputDir: standIn)
        settings.setCustomOutputDir(output)
        try FileManager.default.removeItem(at: output)
        let controller = PipelineController(settings: settings, notifier: notifier, queueEnvironment: environment)
        let queue = makeQueue(recordOnlyIsOn: false)
        controller.configureCallbacks(on: queue)

        await queue.recoverOrphanedRecordings(recordingsDir: staging)

        XCTAssertTrue(try names(in: standIn.appendingPathComponent("recordings")).contains("\(stem)_mix.wav"))
        XCTAssertEqual(notifier.calls.map(\.title), ["Output folder unavailable"])
    }
}
