@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline
@testable import SpeechProcessing
import XCTest

/// How `PipelineController` wires recording retention: the queues it builds
/// share one registry, and a settings change runs a pass by itself. Temp log,
/// staging and output folders only.
@MainActor
final class PipelineControllerRetentionTests: XCTestCase {
    // swiftlint:disable implicitly_unwrapped_optional
    private var tmpDir: URL!
    private var suiteName: String!
    private var settings: AppSettings!
    // swiftlint:enable implicitly_unwrapped_optional

    override func setUp() async throws {
        try await super.setUp()
        tmpDir = try makeTempDirectory(prefix: "PipelineControllerRetention")
        suiteName = "PipelineControllerRetentionTests-\(getpid())-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(DefaultsSuite.open(suiteName))
        settings = AppSettings(
            defaults: defaults,
            apiKeyAccount: "\(suiteName ?? "")-openAI",
            claudeAPIKeyAccount: "\(suiteName ?? "")-claude",
            defaultOutputDir: tmpDir.appendingPathComponent("Output", isDirectory: true),
        )
    }

    override func tearDown() async throws {
        settings = nil
        DefaultsSuite.remove(suiteName)
        try await super.tearDown()
    }

    private func makeController(
        securityScope: SecurityScopeAccess = .live, notifier: RecordingNotifier = RecordingNotifier(),
    ) throws -> PipelineController {
        let logDir = tmpDir.appendingPathComponent("log", isDirectory: true)
        try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        var environment = IsolatedQueueEnvironment.make(logDir: logDir)
        environment.securityScope = securityScope
        let controller = PipelineController(
            settings: settings,
            notifier: notifier,
            queueEnvironment: environment,
            terminalJobStore: TerminalJobStore(path: logDir.appendingPathComponent("terminal_jobs.json")),
        )
        controller.activate { MockEngine() }
        return controller
    }

    /// An eligible recording due under any threshold, on disk under the output
    /// folder.
    private func registerDueRecording(
        in controller: PipelineController,
        stem: String = "20260101_0900_sync_ab12cd34",
        recordedAt: Date = Date(timeIntervalSince1970: 1_767_258_000),
    ) throws -> URL {
        let root = settings.effectiveOutputDir
        let recordings = root.appendingPathComponent("recordings", isDirectory: true)
        try FileManager.default.createDirectory(at: recordings, withIntermediateDirectories: true)
        let mix = recordings.appendingPathComponent("\(stem)_mix.wav")
        try Data("RIFF".utf8).write(to: mix)
        let protocolFile = root.appendingPathComponent("protocols/\(stem).md")
        try FileManager.default.createDirectory(
            at: protocolFile.deletingLastPathComponent(), withIntermediateDirectories: true,
        )
        try Data("# Protocol".utf8).write(to: protocolFile)
        let jobID = UUID()
        let registry = controller.recordingRetention.registry
        registry.register(jobID: jobID, paths: [mix], root: root, recordedAt: recordedAt)
        registry.markEligible(jobID: jobID, output: protocolFile, at: Date())
        return mix
    }

    private var logDir: URL {
        tmpDir.appendingPathComponent("log", isDirectory: true)
    }

    private func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    /// Every queue the controller builds records into the controller's one
    /// registry, so a rebuild cannot strand entries in a registry nothing reads.
    func testBuiltQueuesShareTheControllersRetention() throws {
        let controller = try makeController()
        controller.rebuild()
        let first = controller.queue
        XCTAssertIdentical(first.recordingRetention, controller.recordingRetention)

        controller.rebuild()
        XCTAssertNotIdentical(controller.queue, first, "the second rebuild must install a new queue")
        XCTAssertIdentical(controller.queue.recordingRetention, controller.recordingRetention)
    }

    /// The cleaner asks the current queue which tracks its unfinished jobs
    /// hold, whichever queue started the pass.
    func testTheCleanerSeesTheCurrentQueuesUnfinishedJobs() throws {
        let controller = try makeController()
        controller.rebuild()
        let held = tmpDir.appendingPathComponent("Output/recordings/held_app.wav")
        var job = PipelineJob(
            meetingTitle: "Re-run", appName: "File",
            mixPath: nil, appPath: held, micPath: nil, micDelay: 0,
        )
        job.state = .transcribing
        controller.queue.insertJobForTesting(job)

        XCTAssertTrue(controller.recordingRetention.heldPaths().contains(RecordingRetentionPolicy.pathKey(held)))
    }

    /// Switching retention on clears the backlog right away, without waiting
    /// for the next finished job or the hourly pass.
    func testSwitchingRetentionOnRunsAPass() async throws {
        settings.recordingRetentionEnabled = false
        let controller = try makeController()
        controller.rebuild()
        let mix = try registerDueRecording(in: controller)
        await controller.sweepRetainedRecordings()
        XCTAssertTrue(FileManager.default.fileExists(atPath: mix.path), "switched off, nothing is deleted")

        settings.recordingRetentionEnabled = true
        await waitFor({ !self.exists(mix) }, timeout: .seconds(5))

        XCTAssertFalse(FileManager.default.fileExists(atPath: mix.path))
    }

    /// Shortening the period is a change too, and keeps being observed after
    /// the first one fired.
    func testShorteningThePeriodRunsAPass() async throws {
        settings.recordingRetentionEnabled = true
        settings.recordingRetentionDays = 36500
        let controller = try makeController()
        controller.rebuild()
        let mix = try registerDueRecording(in: controller)
        settings.recordingRetentionDays = 36000
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(FileManager.default.fileExists(atPath: mix.path))

        settings.recordingRetentionDays = 0
        await waitFor({ !self.exists(mix) }, timeout: .seconds(5))

        XCTAssertFalse(FileManager.default.fileExists(atPath: mix.path))
    }

    /// Switching the storage limit on runs a pass by itself, with the age
    /// rule off and before any queue is built, and the user is told.
    func testSwitchingTheStorageLimitOnWarnsTheUser() async throws {
        settings.recordingRetentionEnabled = false
        settings.recordingStorageLimitEnabled = false
        settings.recordingStorageLimitGB = 1
        let notifier = RecordingNotifier()
        let controller = try makeController(notifier: notifier)
        let mix = try registerDueRecording(in: controller)
        let handle = try FileHandle(forWritingTo: mix)
        try handle.truncate(atOffset: 1_000_000_001)
        try handle.close()

        settings.recordingStorageLimitEnabled = true
        await waitFor({ !notifier.calls.isEmpty }, timeout: .seconds(5))

        XCTAssertEqual(notifier.calls.map(\.title), ["Recording storage limit reached"])
        XCTAssertTrue(exists(mix), "the grace period comes first")
    }

    /// A value the stepper only passes through does not act, and the value it
    /// settles on does: going 36500, 0, 20000 must delete the recording due
    /// under 20000 days and keep the one only 0 days would delete.
    func testAValueOnlyPassedThroughDoesNotActButTheSettledOneDoes() async throws {
        settings.recordingRetentionEnabled = true
        settings.recordingRetentionDays = 36500
        let controller = try makeController()
        controller.rebuild()
        // Let the pass the rebuild starts finish first, or it reads the 0 below.
        try await Task.sleep(for: .milliseconds(200))
        let recent = try registerDueRecording(in: controller)
        let ancient = try registerDueRecording(
            in: controller, stem: "19700101_0000_old_cd34ab12", recordedAt: Date(timeIntervalSince1970: 0),
        )

        settings.recordingRetentionDays = 0
        try await Task.sleep(for: .milliseconds(50))
        settings.recordingRetentionDays = 20000
        await waitFor({ !self.exists(ancient) }, timeout: .seconds(5))

        XCTAssertFalse(exists(ancient), "the settled 20000 days must have run a pass")
        XCTAssertTrue(exists(recent), "the passing value 0 must not have deleted anything")
    }

    /// The launch and hourly passes run before any queue is built, so an
    /// overdue backlog is cleaned with watching off.
    func testTheLaunchPassRunsBeforeABuiltQueueIsInstalled() async throws {
        settings.recordingRetentionEnabled = true
        settings.recordingRetentionDays = 0
        let controller = try makeController()
        let mix = try registerDueRecording(in: controller)

        await controller.sweepRetainedRecordings()

        XCTAssertFalse(exists(mix))
    }

    /// A pass is no place to report the output folder unavailable: that is
    /// told where output is written, and a pass at launch or on the hour would
    /// raise it with nothing being recorded.
    func testAPassBeforeABuiltQueueDoesNotReportTheOutputFolderUnavailable() async throws {
        settings.recordingRetentionEnabled = true
        let notifier = RecordingNotifier()
        let controller = try makeController(notifier: notifier)
        _ = try registerDueRecording(in: controller)
        settings.customOutputDirBookmark = Data([0xDE, 0xAD, 0xBE, 0xEF]) // never resolves
        let before = notifier.calls.count

        await controller.sweepRetainedRecordings()

        XCTAssertEqual(notifier.calls.count, before, "\(notifier.calls.map(\.title))")
    }

    /// Before a queue is built the snapshot is not loaded, so a pass then reads
    /// it itself: a job the restore would bring back keeps every track it
    /// names, while a recording no job needs is still deleted.
    func testAPassBeforeABuiltQueueKeepsAudioARestorableJobNeeds() async throws {
        settings.recordingRetentionEnabled = true
        settings.recordingRetentionDays = 0
        let controller = try makeController()
        let needed = try registerDueRecording(in: controller)
        let unneeded = try registerDueRecording(in: controller, stem: "20260102_0900_other_ef56ab12")
        let waiting = PipelineJob(
            meetingTitle: "Re-import", appName: "File",
            mixPath: needed, appPath: nil, micPath: nil, micDelay: 0,
        )
        try JSONEncoder().encode([waiting]).write(to: logDir.appendingPathComponent(PipelineSnapshot.snapshotFilename))

        await controller.sweepRetainedRecordings()

        XCTAssertTrue(exists(needed), "a job in the snapshot still needs it")
        XCTAssertFalse(exists(unneeded), "the pass itself ran")
    }

    /// The same for a saved job this version cannot read.
    func testAPassBeforeABuiltQueueKeepsAudioOfAnUnreadableJob() async throws {
        settings.recordingRetentionEnabled = true
        settings.recordingRetentionDays = 0
        let controller = try makeController()
        let needed = try registerDueRecording(in: controller)
        let json = #"[{"state":"summarizing","mixPath":"\#(needed.absoluteString)"}]"#
        try Data(json.utf8).write(to: logDir.appendingPathComponent(PipelineSnapshot.snapshotFilename))

        await controller.sweepRetainedRecordings()

        XCTAssertTrue(exists(needed))
    }

    /// Before a queue is built, a pass treats the output folder as a built
    /// queue would: with a custom folder's access held, entries recorded
    /// under an earlier folder are out of reach and kept.
    func testAPassBeforeABuiltQueueKeepsEntriesUnderAnEarlierFolder() async throws {
        settings.recordingRetentionEnabled = true
        settings.recordingRetentionDays = 0
        let granting = SecurityScopeAccess(start: { _ in true }, stop: { _ in })
        let controller = try makeController(securityScope: granting)
        let earlier = try registerDueRecording(in: controller)
        let chosen = tmpDir.appendingPathComponent("Chosen", isDirectory: true)
        try FileManager.default.createDirectory(at: chosen, withIntermediateDirectories: true)
        settings.setCustomOutputDir(chosen)
        let current = try registerDueRecording(in: controller, stem: "20260103_0900_now_aa11bb22")

        await controller.sweepRetainedRecordings()

        XCTAssertTrue(exists(earlier), "an entry under the earlier folder is out of reach")
        XCTAssertFalse(exists(current), "the chosen folder's entry is deleted")
    }

    /// A snapshot that cannot be read leaves the pass blind to restorable
    /// jobs, so it deletes nothing until a built queue takes over.
    func testAnUnreadableSnapshotStopsAPassBeforeABuiltQueue() async throws {
        settings.recordingRetentionEnabled = true
        settings.recordingRetentionDays = 0
        let controller = try makeController()
        let mix = try registerDueRecording(in: controller)
        try Data("not json".utf8).write(to: logDir.appendingPathComponent(PipelineSnapshot.snapshotFilename))

        await controller.sweepRetainedRecordings()

        XCTAssertTrue(exists(mix))
    }

    // MARK: - What Settings asks before

    private func allDue(_ days: Int = 0) -> RecordingRetentionSettings {
        RecordingRetentionSettings(enabled: true, days: days)
    }

    /// The number in the question and what the pass then does, for every kind
    /// of entry, before and after a queue is built.
    func testTheCountIsWhatAPassDeletes() async throws {
        for isBuilt in [false, true] {
            settings.recordingRetentionEnabled = false
            let controller = try makeController()
            if isBuilt { controller.rebuild() }
            let registry = controller.recordingRetention.registry
            var mixes: [URL] = []
            for (stem, recordedAt) in [("due1", Date(timeIntervalSince1970: 0)), ("due2", Date(timeIntervalSince1970: 0)), ("recent", Date())] {
                try mixes.append(registerDueRecording(in: controller, stem: "\(isBuilt)_\(stem)", recordedAt: recordedAt))
            }
            let withoutNotes = try registerDueRecording(in: controller, stem: "\(isBuilt)_nonotes", recordedAt: Date(timeIntervalSince1970: 0))
            try FileManager.default.removeItem(at: settings.effectiveOutputDir.appendingPathComponent("protocols/\(isBuilt)_nonotes.md"))
            let unfinished = settings.effectiveOutputDir.appendingPathComponent("recordings/\(isBuilt)_unfinished_mix.wav")
            try Data("RIFF".utf8).write(to: unfinished)
            registry.register(jobID: UUID(), paths: [unfinished], root: settings.effectiveOutputDir, recordedAt: Date(timeIntervalSince1970: 0))
            mixes += [withoutNotes, unfinished]

            XCTAssertEqual(controller.recordingsDeleted(by: allDue(30)), 2, "built: \(isBuilt)")
            XCTAssertEqual(mixes.count { exists($0) }, 5, "counting deletes nothing")
            settings.recordingRetentionDays = 30
            settings.recordingRetentionEnabled = true
            await waitFor({ mixes.count { self.exists($0) } <= 3 }, timeout: .seconds(5))
            await controller.sweepRetainedRecordings()
            XCTAssertEqual(mixes.map(exists), [false, false, true, true, true], "built: \(isBuilt)")
        }
    }

    /// Each of these goes with a later pass, and nobody would ask again.
    func testACountThatCannotBeToldIsNoZero() throws {
        let controller = try makeController()
        XCTAssertEqual(controller.recordingsDeleted(by: allDue()), 0, "nothing listed")
        let mix = try registerDueRecording(in: controller)
        XCTAssertEqual(controller.recordingsDeleted(by: allDue()), 1)
        let snapshot = logDir.appendingPathComponent(PipelineSnapshot.snapshotFilename)
        try Data("not json".utf8).write(to: snapshot)
        XCTAssertNil(controller.recordingsDeleted(by: allDue()), "the snapshot cannot be read")
        try FileManager.default.removeItem(at: snapshot)

        controller.recordingRetention.heldPaths = { [RecordingRetentionPolicy.pathKey(mix)] }
        XCTAssertNil(controller.recordingsDeleted(by: allDue()), "a job holds it")
        XCTAssertEqual(controller.recordingsDeleted(by: allDue(36500)), 0, "held, and not due either")
        controller.recordingRetention.heldPaths = { [] }

        let output = settings.effectiveOutputDir
        try FileManager.default.moveItem(at: output, to: tmpDir.appendingPathComponent("Unplugged"))
        XCTAssertNil(controller.recordingsDeleted(by: allDue()), "the folder is not there")
    }

    func testRecordingsUnderAnEarlierFolderAreNotCounted() throws {
        let controller = try makeController(securityScope: SecurityScopeAccess(start: { _ in true }, stop: { _ in }))
        _ = try registerDueRecording(in: controller)
        let chosen = tmpDir.appendingPathComponent("Chosen", isDirectory: true)
        try FileManager.default.createDirectory(at: chosen, withIntermediateDirectories: true)
        settings.setCustomOutputDir(chosen)
        XCTAssertEqual(controller.recordingsDeleted(by: allDue()), 0)
        _ = try registerDueRecording(in: controller, stem: "20260103_0900_now_aa11bb22")
        XCTAssertEqual(controller.recordingsDeleted(by: allDue()), 1)
    }

    /// Neither the delay after a change nor a pass that starts meanwhile, as at
    /// launch, on the hour or after a job, may act on a change that waits for
    /// its answer.
    func testNothingIsDeletedWhileTheQuestionIsOpen() async throws {
        for isOn in [false, true] {
            settings.recordingRetentionEnabled = isOn
            settings.recordingRetentionDays = 36500
            let controller = try makeController()
            controller.rebuild()
            let mix = try registerDueRecording(in: controller, stem: "20260101_0900_\(isOn)_ab12cd34")
            let draft = RecordingRetentionPeriodDraft(settings: settings, settleDelay: .milliseconds(50)) { controller.recordingsDeleted(by: $0) }
            if isOn {
                draft.step(to: 7, in: settings)
                await waitFor({ draft.question != nil }, timeout: .seconds(5))
            } else {
                draft.text = "7"
                draft.switchDeletion(on: true, in: settings)
            }
            let question = try XCTUnwrap(draft.question)
            XCTAssertEqual(question, .init(days: 7, count: 1))

            try await Task.sleep(for: PipelineController.retentionSettleDelay + .milliseconds(500))
            controller.recordingRetention.settle()
            await controller.sweepRetainedRecordings()
            XCTAssertTrue(exists(mix), "on before: \(isOn)")

            draft.confirm(question, in: settings)
            await waitFor({ !self.exists(mix) }, timeout: .seconds(5))
            XCTAssertFalse(exists(mix), "the answer was yes")
        }
    }

    /// Going back to an earlier output folder, a chosen one or the default,
    /// puts what was recorded there in reach of the next pass, which the change
    /// itself starts. The test process can open every folder, as the sandboxed
    /// app can one that was just picked in the open panel.
    func testGoingBackToAnEarlierFolderAsksBeforeItDeletes() async throws {
        for scope in Scope.allCases {
            for direction in ["default to own", "own to default", "own to own"] {
                for isBuilt in [false, true] {
                    try await assertGoingBackAsks(scope: scope, direction: direction, isBuilt: isBuilt)
                }
            }
        }
    }

    /// Which folders a security scope opens on: in the sandbox not on the
    /// default one, and on none when the system refuses.
    private enum Scope: CaseIterable {
        case all, notTheDefault, nowhere
    }

    private func assertGoingBackAsks(scope: Scope, direction: String, isBuilt: Bool) async throws {
        let name = "\(scope), \(direction), built: \(isBuilt)"
        settings.clearCustomOutputDir()
        settings.recordingRetentionEnabled = true
        settings.recordingRetentionDays = 30
        let defaultPath = settings.effectiveOutputDir.path
        let controller = try makeController(securityScope: SecurityScopeAccess(start: { url in
            scope == .all || (scope == .notTheDefault && url.path != defaultPath)
        }, stop: { _ in }))
        func choose(_ folder: URL?) {
            if let folder { settings.setCustomOutputDir(folder) } else { settings.clearCustomOutputDir() }
        }
        let earlier = try direction == "own to default" ? nil : makeFolder("Earlier, \(name)")
        choose(earlier)
        let old = try registerDueRecording(in: controller, stem: "old \(name)", recordedAt: Date(timeIntervalSince1970: 0))
        let recent = try registerDueRecording(in: controller, stem: "recent \(name)", recordedAt: Date())
        try choose(direction == "default to own" ? nil : makeFolder("Current, \(name)"))
        let current = settings.effectiveOutputDir
        if isBuilt { controller.rebuild() }

        let change = OutputFolderChange(countDeleted: controller.recordingsDeleted(byChoosing:))
        change.choose(earlier, in: settings)
        let question = try XCTUnwrap(change.question, name)
        XCTAssertEqual(question, .init(folder: earlier, days: 30, count: 1), name)
        await controller.sweepRetainedRecordings()
        change.cancel()
        await controller.sweepRetainedRecordings()
        XCTAssertTrue(exists(old), "nothing goes before the yes, \(name)")
        XCTAssertEqual(settings.effectiveOutputDir, current, name)

        change.confirm(question, in: settings)
        await controller.sweepRetainedRecordings()
        await waitFor({ !self.exists(old) }, timeout: .seconds(5))
        XCTAssertEqual([old, recent].map(exists), [false, true], "what was asked is what goes, \(name)")
        controller.recordingRetention.registry.remove(controller.recordingRetention.registry.entries)
    }

    /// The storage limit neither counts nor deletes there: a warning given
    /// for the folder in use would cover recordings nobody was warned about.
    func testTheStorageLimitLeavesAnEarlierFolderAlone() async throws {
        settings.recordingStorageLimitEnabled = true
        let controller = try makeController(securityScope: SecurityScopeAccess(start: { _ in false }, stop: { _ in }))
        try settings.setCustomOutputDir(makeFolder("Earlier"))
        _ = try registerDueRecording(in: controller)
        settings.clearCustomOutputDir()
        for isBuilt in [false, true] {
            if isBuilt { controller.rebuild() }
            settings.recordingStorageStatus = nil
            controller.recordingRetention.settle()
            await controller.sweepRetainedRecordings()
            XCTAssertEqual(try XCTUnwrap(settings.recordingStorageStatus).totalBytes, 0, "built: \(isBuilt)")
        }
    }

    /// Only what the change brings into reach is asked about: the rest goes
    /// whatever folder is chosen.
    func testAFolderThatBringsNothingBackDoesNotAsk() throws {
        let controller = try makeController(securityScope: SecurityScopeAccess(start: { _ in true }, stop: { _ in }))
        let first = try makeFolder("First")
        XCTAssertEqual(controller.recordingsDeleted(byChoosing: first), 0, "off, nothing listed")
        settings.setCustomOutputDir(first)
        _ = try registerDueRecording(in: controller)
        let second = try makeFolder("Second")
        settings.recordingRetentionDays = 0
        XCTAssertEqual(controller.recordingsDeleted(byChoosing: second), 0, "off")
        settings.recordingRetentionEnabled = true
        controller.recordingRetention.settle()
        XCTAssertEqual(controller.recordingsDeleted(byChoosing: second), 0, "another one leaves it out of reach")
        XCTAssertEqual(controller.recordingsDeleted(byChoosing: first), 0, "the one in use")
        settings.setCustomOutputDir(second)
        XCTAssertEqual(controller.recordingsDeleted(byChoosing: first), 1)
        try FileManager.default.moveItem(at: first.appendingPathComponent("recordings"), to: tmpDir.appendingPathComponent("Gone"))
        XCTAssertNil(controller.recordingsDeleted(byChoosing: first), "its recordings cannot be listed")
        settings.clearCustomOutputDir()
        XCTAssertNil(controller.recordingsDeleted(byChoosing: first), "nor from the default folder")
    }

    private func makeFolder(_ name: String) throws -> URL {
        let folder = tmpDir.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }
}
