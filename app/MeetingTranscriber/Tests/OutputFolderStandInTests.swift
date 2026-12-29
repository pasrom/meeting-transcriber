@testable import Audio
@testable import Core
@testable import MeetingTranscriber
import os
@testable import Pipeline
import XCTest

/// The default output folder while it only stands in for a chosen one that
/// cannot be reached, through `PipelineController`: neither retention nor
/// Compress Existing Recordings touches what is there. Temp log, staging and output folders only.
@MainActor
final class OutputFolderStandInTests: XCTestCase {
    // swiftlint:disable implicitly_unwrapped_optional
    private var tmpDir: URL!
    private var suiteName: String!
    private var settings: AppSettings!
    // swiftlint:enable implicitly_unwrapped_optional

    override func setUp() async throws {
        try await super.setUp()
        tmpDir = try makeTempDirectory(prefix: "OutputFolderStandIn")
        suiteName = "OutputFolderStandInTests-\(getpid())-\(UUID().uuidString)"
        settings = try makeSettings(XCTUnwrap(DefaultsSuite.open(suiteName)))
    }

    private func makeSettings(_ defaults: UserDefaults) -> AppSettings {
        AppSettings(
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
        notifier: RecordingNotifier = RecordingNotifier(), mounting: (@Sendable () -> Void)? = nil,
    ) throws -> PipelineController {
        let logDir = try makeFolder("log")
        var environment = IsolatedQueueEnvironment.make(logDir: logDir)
        environment.probeKeptRecordingCodec = { .available }
        if let mounting { environment.mountOutputVolume = { _ in mounting() } }
        let controller = PipelineController(
            settings: settings, notifier: notifier, queueEnvironment: environment,
            terminalJobStore: TerminalJobStore(path: logDir.appendingPathComponent("terminal_jobs.json")),
        )
        controller.activate { MockEngine() }
        return controller
    }

    /// A finished recording of 1970 in `folder`, the default one by default, due
    /// under any period, and with `marked` owed the conversion to FLAC.
    private func registerOldRecording(
        in controller: PipelineController, folder: String = "Output", stem: String = "old", marked: Bool = false, savedAt: Date = Date(),
    ) throws -> URL {
        let root = folder == "Output" ? settings.defaultOutputDir : try XCTUnwrap(settings.customOutputDir)
        let mix = try makeFolder("\(folder)/recordings").appendingPathComponent("\(stem)_mix.wav")
        try AudioMixer.saveWAV(
            samples: [Float](repeating: 0.25, count: AudioConstants.targetSampleRate),
            sampleRate: AudioConstants.targetSampleRate, url: mix,
        )
        let notes = try makeFolder("\(folder)/protocols").appendingPathComponent("\(stem).md")
        try Data("# Protocol".utf8).write(to: notes)
        let jobID = UUID()
        let registry = controller.recordingRetention.registry
        registry.register(jobID: jobID, paths: [mix], root: root, recordedAt: Date(timeIntervalSince1970: 0))
        registry.markEligible(jobID: jobID, output: notes, at: savedAt)
        if marked { registry.markAwaiting(.flac, jobID: jobID, root: root) }
        return mix
    }

    private func makeFolder(_ name: String) throws -> URL {
        let folder: URL = tmpDir.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    private func rule(_ days: Int) -> RecordingRetentionSettings {
        RecordingRetentionSettings(enabled: true, days: days)
    }

    /// With the chosen folder out of reach, output goes to the default one.
    /// Nobody was asked about what is there, so neither rule acts on it, and
    /// going there for good asks like any other change.
    func testNothingIsDeletedInTheFolderStandingInForTheChosenOne() async throws {
        for isBuilt in [false, true] {
            settings.clearCustomOutputDir()
            settings.recordingRetentionEnabled = true
            settings.recordingRetentionDays = 30
            settings.recordingStorageLimitEnabled = true
            settings.recordingStorageLimitGB = 1
            let notifier = RecordingNotifier()
            let controller = try makeController(notifier: notifier)
            let old = try registerOldRecording(in: controller, stem: "old_\(isBuilt)")
            let handle = try FileHandle(forWritingTo: old)
            try handle.truncate(atOffset: 1_000_000_001)
            try handle.close()
            settings.customOutputDirBookmark = Data([0xDE, 0xAD, 0xBE, 0xEF]) // never resolves
            if isBuilt { controller.rebuild() }

            await controller.sweepRetainedRecordings()
            XCTAssertTrue(exists(old), "built: \(isBuilt)")
            XCTAssertFalse(notifier.calls.map(\.title).contains("Recording storage limit reached"), "built: \(isBuilt)")

            let change = OutputFolderChange(countDeleted: controller.recordingsDeleted(byChoosing:))
            change.choose(nil, in: settings)
            let question = try XCTUnwrap(change.question, "built: \(isBuilt)")
            XCTAssertEqual(question, .init(folder: nil, days: 30, count: 1), "built: \(isBuilt)")
            change.confirm(question, in: settings)
            await controller.sweepRetainedRecordings()
            XCTAssertFalse(exists(old), "the answer was yes, built: \(isBuilt)")
        }
    }

    /// The chosen folder is back, but the queue still writes into the default one.
    func testAQueueStillOnTheDefaultFolderDeletesNothingThereOnceTheChosenOneIsBack() async throws {
        settings.recordingRetentionEnabled = true
        settings.recordingRetentionDays = 30
        let controller = try makeController()
        let old = try registerOldRecording(in: controller)
        let chosen = try makeFolder("Chosen")
        settings.setCustomOutputDir(chosen)
        try FileManager.default.removeItem(at: chosen)
        controller.rebuild()
        XCTAssertEqual(controller.queue.outputDir, settings.defaultOutputDir, "test premise: the queue is on the default folder")
        _ = try makeFolder("Chosen")
        XCTAssertEqual(settings.effectiveOutputDir.lastPathComponent, "Chosen", "test premise: the chosen folder is back")

        await controller.sweepRetainedRecordings()

        XCTAssertTrue(exists(old))
    }

    /// The rule was switched on for the chosen folder, so it goes on there. The
    /// default folder only stood in, before the return and after it.
    func testTheReturnDeletesInTheChosenFolderOnly() async throws {
        let (controller, notifier) = try controllerWithTheChosenFolderAway()
        await waitFor(!notifier.calls.isEmpty, timeout: .seconds(5))
        let unasked = try registerOldRecording(in: controller)
        await controller.sweepRetainedRecordings()
        XCTAssertTrue(exists(unasked), "while the folder is away")

        _ = try makeFolder("Chosen")
        let due = try registerOldRecording(in: controller, folder: "Chosen")
        await controller.volumeWasMounted()
        await waitFor(!exists(due), timeout: .seconds(5))
        await controller.sweepRetainedRecordings()

        XCTAssertFalse(exists(due), "the rule holds again")
        XCTAssertTrue(exists(unasked), "nobody was asked about this folder")
        XCTAssertEqual(controller.recordingsDeleted(byChoosing: nil), 1, "asked about once it is chosen")
    }

    /// A meeting that waits for names keeps the queue on the default folder.
    func testTheReturnDeletesNothingWhileTheQueueStays() async throws {
        let (controller, notifier) = try controllerWithTheChosenFolderAway()
        await waitFor(!notifier.calls.isEmpty, timeout: .seconds(5))
        let unasked = try registerOldRecording(in: controller)
        controller.queue.insertJobForTesting(mixPath: tmpDir.appendingPathComponent("a.wav"), state: .speakerNamingPending)

        _ = try makeFolder("Chosen")
        await controller.volumeWasMounted()
        XCTAssertEqual(controller.queue.outputDir, settings.defaultOutputDir, "test premise: the queue stays")
        await controller.sweepRetainedRecordings()

        XCTAssertTrue(exists(unasked))
    }

    /// The files could not be saved elsewhere while the folder was away, and
    /// Settings showed no warning, so the return gives a new 24 hours. The
    /// passes that follow do not repeat the message; the next absence does.
    func testAStorageWarningGivenBeforeTheFolderWentAwayStartsAnewOnceForEachAbsence() async throws {
        settings = makeSettings(InMemoryDefaults())
        settings.recordingStorageLimitEnabled = true
        settings.recordingStorageLimitGB = 1
        let (controller, notifier) = try controllerWithTheChosenFolderAway()
        await waitFor(!notifier.calls.isEmpty, timeout: .seconds(5))
        try await assertTheStorageWarningStartsAnewOnceForEachAbsence(controller, notifier)
    }

    /// The same after a launch that found the folder away and has built no queue yet.
    func testAStorageWarningGivenBeforeTheFolderWentAwayStartsAnewOnceForEachAbsenceBeforeAQueueIsBuilt() async throws {
        settings = makeSettings(InMemoryDefaults())
        settings.recordingStorageLimitEnabled = true
        settings.recordingStorageLimitGB = 1
        let (controller, notifier) = try controllerWithTheChosenFolderAway(isBuilt: false)
        try await assertTheStorageWarningStartsAnewOnceForEachAbsence(controller, notifier)
        XCTAssertNil(controller.queue.recordingRetention, "test premise: no queue was built")
    }

    /// `controller` has to be the only one on `settings`, as in the app: the
    /// stored warning is in the settings, and a pass of a second controller,
    /// which does not know the recording, clears it between two passes of the
    /// first, which then warns again.
    private func assertTheStorageWarningStartsAnewOnceForEachAbsence(
        _ controller: PipelineController, _ notifier: RecordingNotifier,
    ) async throws {
        settings.recordingRetentionEnabled = false
        let warnings = { notifier.calls.count { $0.title == "Recording storage limit reached" } }
        let long = Date().addingTimeInterval(-25 * 3600)
        let chosen = try makeFolder("Chosen")
        let recording = try registerOldRecording(in: controller, folder: "Chosen", stem: "big", savedAt: long.addingTimeInterval(-60))
        let handle = try FileHandle(forWritingTo: recording)
        try handle.truncate(atOffset: 1_000_000_001)
        try handle.close()
        let root = try RecordingRetentionPolicy.pathKey(XCTUnwrap(settings.customOutputDir))

        for absence in 1 ... 2 {
            settings.recordingStorageAlarm.save(RecordingStorageWarning(since: long, limitBytes: 1_000_000_000, root: root))
            let away = tmpDir.appendingPathComponent("Away", isDirectory: true)
            // Not a rename the bookmark could follow.
            try FileManager.default.copyItem(at: chosen, to: away)
            try FileManager.default.removeItem(at: chosen)
            await controller.sweepRetainedRecordings()
            await controller.sweepRetainedRecordings()
            XCTAssertEqual(warnings(), absence - 1, "while it is away")

            try FileManager.default.copyItem(at: away, to: chosen)
            try FileManager.default.removeItem(at: away)
            await controller.volumeWasMounted()
            await controller.sweepRetainedRecordings()
            await controller.sweepRetainedRecordings()
            XCTAssertTrue(exists(recording), "absence \(absence)")
            XCTAssertEqual(warnings(), absence)
        }
    }

    /// One given for the default folder, while that was the chosen one, is not
    /// about the folder that is away.
    func testAStorageWarningForTheFolderStandingInIsKept() async throws {
        settings.recordingStorageLimitEnabled = true
        let (controller, notifier) = try controllerWithTheChosenFolderAway()
        await waitFor(!notifier.calls.isEmpty, timeout: .seconds(5))
        _ = try registerOldRecording(in: controller)
        let warning = RecordingStorageWarning(
            since: Date(timeIntervalSince1970: 1_800_000_000), limitBytes: 1, root: RecordingRetentionPolicy.pathKey(settings.defaultOutputDir),
        )
        settings.recordingStorageAlarm.save(warning)

        await controller.sweepRetainedRecordings()
        await controller.sweepRetainedRecordings()

        XCTAssertEqual(settings.recordingStorageAlarm.load(), warning)
        XCTAssertFalse(notifier.calls.map(\.title).contains("Recording storage limit reached"))
    }

    /// What Settings asks for its note: true until the queue has left the
    /// default folder, not only until the chosen one can be reached.
    func testTheQueueIsOnTheStandInUntilItHasMovedBack() async throws {
        let (controller, notifier) = try controllerWithTheChosenFolderAway()
        await waitFor(!notifier.calls.isEmpty, timeout: .seconds(5))
        XCTAssertTrue(controller.queueIsOnStandIn)
        let waiting = controller.queue.insertJobForTesting(mixPath: tmpDir.appendingPathComponent("a.wav"), state: .speakerNamingPending)

        _ = try makeFolder("Chosen")
        await controller.volumeWasMounted()
        XCTAssertTrue(controller.queueIsOnStandIn, "the queue stays while a meeting waits for names")

        controller.queue.removeJob(id: waiting)
        await controller.volumeWasMounted()
        XCTAssertFalse(controller.queueIsOnStandIn)
    }

    func testARecordingDismissedWhileTheChosenFolderIsAwayGoesThereOnceItIsBack() async throws {
        let chosen = try makeFolder("Chosen")
        settings.setCustomOutputDir(chosen)
        let controller = try makeController()
        controller.rebuild()
        let mix = try makeFolder("log/staging").appendingPathComponent("20261030_120000\(RecordingFileSuffix.mix)")
        try FileManager.default.moveItem(at: createTestAudioFile(in: tmpDir), to: mix)
        let id = controller.queue.insertJobForTesting(mixPath: mix, state: .error)
        try FileManager.default.removeItem(at: chosen)

        controller.queue.removeJob(id: id)
        await controller.queue.lastRecordingRelocation?.value
        XCTAssertTrue(exists(mix), "no other folder is the right one")
        XCTAssertFalse(exists(chosen), "created anew, under the drive that comes back")

        _ = try makeFolder("Chosen")
        await controller.volumeWasMounted()
        await controller.queue.lastLeftoverMove?.value

        XCTAssertFalse(exists(mix))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: chosen.appendingPathComponent("recordings").path).count, 1)
    }

    /// Dismiss is a click: mounting a share can bring up its login dialog, and
    /// nothing is saved elsewhere that would need a notice.
    func testDismissingMountsNothingWhileTheChosenFolderIsAway() async throws {
        try await assertDismissingMountsNothing { try FileManager.default.removeItem(at: $0) }
    }

    /// A drive that came back under another name: the old path would be created anew.
    func testDismissingLeavesTheRecordingWhenTheChosenFolderHasAnotherPath() async throws {
        try await assertDismissingMountsNothing { chosen in
            try FileManager.default.moveItem(at: chosen, to: tmpDir.appendingPathComponent("Renamed", isDirectory: true))
        }
    }

    func testDismissingMountsNothingAfterAnotherFolderThatIsAwayWasChosen() async throws {
        try await assertDismissingMountsNothing { chosen in
            try FileManager.default.removeItem(at: chosen)
            let other = try makeFolder("Other")
            settings.setCustomOutputDir(other)
            try FileManager.default.removeItem(at: other)
        }
    }

    /// An empty folder at the chosen path while the volume is gone. The
    /// bookmark resolves to it, as stale, and the recording would disappear
    /// under the volume once that is back.
    func testAnEmptyFolderInPlaceOfTheUnmountedOneIsNotTheChosenFolder() async throws {
        let volume = try TestVolume(
            image: tmpDir.appendingPathComponent("volume.dmg"), mountPoint: makeFolder("Volume"),
        )
        addTeardownBlock {
            try await volume.detach(until: .ejected)
            XCTAssertNil(try volume.attachedDevice(), "the disk image stays attached")
        }
        try volume.createAndMount()
        XCTAssertTrue(try volume.isMounted(), "test premise: the volume is mounted")
        try settings.setCustomOutputDir(makeFolder("Volume/Output"))
        let controller = try makeController {}
        controller.rebuild()
        let isThere = await controller.queue.outputFolderIsThere()
        XCTAssertTrue(isThere, "test premise: the volume is mounted")

        try await volume.detach(until: .unmounted)
        guard try !volume.isMounted() else {
            XCTFail("test premise: the volume is gone")
            return
        }
        XCTAssertFalse(exists(tmpDir.appendingPathComponent("Volume/Output")), "test premise: its folder went with it")
        _ = try makeFolder("Volume/Output")

        let isStillThere = await controller.queue.outputFolderIsThere()
        XCTAssertFalse(isStillThere)
    }

    private func assertDismissingMountsNothing(after change: (URL) throws -> Void) async throws {
        let chosen = try makeFolder("Chosen")
        settings.setCustomOutputDir(chosen)
        let mounts = OSAllocatedUnfairLock(initialState: 0)
        let notifier = RecordingNotifier()
        let controller = try makeController(notifier: notifier) { mounts.withLock { $0 += 1 } }
        controller.rebuild()
        let mix = try makeFolder("log/staging").appendingPathComponent("20261030_120000\(RecordingFileSuffix.mix)")
        try FileManager.default.moveItem(at: createTestAudioFile(in: tmpDir), to: mix)
        let queue = controller.queue
        let id = queue.insertJobForTesting(mixPath: mix, state: .error)
        // Keeps the queue: a new one looks for its folder on its own account.
        queue.insertJobForTesting(mixPath: tmpDir.appendingPathComponent("a.wav"), state: .speakerNamingPending)
        try change(chosen)

        queue.removeJob(id: id)
        await queue.lastRecordingRelocation?.value

        XCTAssertEqual(mounts.withLock(\.self), 0)
        XCTAssertEqual(notifier.calls.map(\.title), [])
        XCTAssertFalse(exists(chosen))
        XCTAssertTrue(exists(mix))
        XCTAssertEqual(queue.stagingLeftovers.load().map(\.mix?.lastPathComponent), [mix.lastPathComponent])
        XCTAssertIdentical(controller.queue, queue, "test premise")
    }

    /// With the queue built on the default folder. The notice comes once the
    /// look for the chosen one that this starts is over. Without `isBuilt`
    /// there is no queue and no notice.
    private func controllerWithTheChosenFolderAway(isBuilt: Bool = true) throws -> (PipelineController, RecordingNotifier) {
        settings.recordingRetentionEnabled = true
        settings.recordingRetentionDays = 30
        let chosen = try makeFolder("Chosen")
        settings.setCustomOutputDir(chosen)
        try FileManager.default.removeItem(at: chosen)
        let notifier = RecordingNotifier()
        let controller = try makeController(notifier: notifier)
        if isBuilt { controller.rebuild() }
        return (controller, notifier)
    }

    /// Switching deletion on while the chosen folder is away: nothing goes in
    /// the default folder, but what is due elsewhere may go once the chosen
    /// one is back, so its number is unknown rather than zero.
    func testTheCountWhileTheChosenFolderIsAway() throws {
        let controller = try makeController()
        _ = try registerOldRecording(in: controller)
        settings.customOutputDirBookmark = Data([0xDE, 0xAD, 0xBE, 0xEF]) // never resolves
        XCTAssertEqual(controller.recordingsDeleted(by: rule(0)), 0, "the default folder is left alone")

        let away = tmpDir.appendingPathComponent("Away", isDirectory: true)
        let jobID = UUID()
        let registry = controller.recordingRetention.registry
        registry.register(jobID: jobID, paths: [away.appendingPathComponent("recordings/a_mix.wav")], root: away, recordedAt: Date(timeIntervalSince1970: 0))
        registry.markEligible(jobID: jobID, output: away.appendingPathComponent("a.md"), at: Date())
        XCTAssertNil(controller.recordingsDeleted(by: rule(0)))
        XCTAssertEqual(controller.recordingsDeleted(by: rule(36500)), 0, "not due")
    }

    /// Compress Existing Recordings takes recordings from any time, so not in a
    /// folder the user did not choose. A run by itself takes only what was
    /// marked under the user's own setting, and goes on there.
    func testCompressExistingSkipsTheFolderStandingInForTheChosenOne() async throws {
        settings.compressKeptRecordings = true
        for isBuilt in [false, true] {
            settings.clearCustomOutputDir()
            let controller = try makeController()
            await controller.compactionLaunch?.value
            let mix = try registerOldRecording(in: controller, stem: "mix_\(isBuilt)", marked: true)
            settings.customOutputDirBookmark = Data([0xDE, 0xAD, 0xBE, 0xEF]) // never resolves
            if isBuilt { controller.rebuild() }

            await controller.compressExistingRecordings()
            XCTAssertTrue(exists(mix), "built: \(isBuilt)")
            XCTAssertEqual(controller.recordingCompaction.lastRequestedRun?.notRun, .outputFolderAway, "built: \(isBuilt)")

            await controller.compactRecordings()
            XCTAssertFalse(exists(mix), "marked, built: \(isBuilt)")
            XCTAssertTrue(exists(mix.deletingPathExtension().appendingPathExtension("flac")), "built: \(isBuilt)")
        }
    }
}

/// A small disk image that a test mounts and takes away again.
private struct TestVolume {
    enum Goal { case unmounted, ejected }

    let image: URL
    let mountPoint: URL

    func createAndMount() throws {
        for arguments in [
            ["create", "-size", "2m", "-fs", "HFS+", "-volname", "OutputFolderStandIn", image.path],
            ["attach", "-nobrowse", "-mountpoint", mountPoint.path, image.path],
        ] {
            XCTAssertEqual(try hdiutil(arguments).status, 0, "hdiutil \(arguments[0])")
        }
    }

    /// Whether the mount point is on another device than the folder it is in.
    func isMounted() throws -> Bool {
        let devices = try [mountPoint, mountPoint.deletingLastPathComponent()].map { folder in
            try XCTUnwrap(FileManager.default.attributesOfItem(atPath: folder.path)[.systemNumber] as? Int)
        }
        return devices[0] != devices[1]
    }

    /// Detaches until `goal` is reached, five times at most; the caller checks
    /// it. hdiutil can report "resource busy" for a volume that is unmounted, so
    /// its exit code decides nothing. By device and not by mount point, which
    /// names nothing once only the eject is left.
    func detach(until goal: Goal) async throws {
        for attempt in 1 ... 5 {
            guard let device = try attachedDevice() else { return }
            if goal == .unmounted, try !isMounted() { return }
            if attempt > 1 { try await Task.sleep(for: .seconds(1)) }
            _ = try hdiutil(["detach", "-force", device])
        }
    }

    /// The disk the image is attached as, nil when it is not. Looked up each
    /// time, since the number of an ejected disk can go to another image.
    func attachedDevice() throws -> String? {
        let info = try hdiutil(["info", "-plist"])
        XCTAssertEqual(info.status, 0, "hdiutil info")
        let plist = try PropertyListSerialization.propertyList(from: info.output, format: nil) as? [String: Any]
        let images = try XCTUnwrap(plist?["images"] as? [[String: Any]])
        let path = image.resolvingSymlinksInPath().path
        let attached = images.first { entry in
            (entry["image-path"] as? String).map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path } == path
        }
        guard let attached else { return nil }
        // The whole disk has the shortest name: /dev/disk4 before /dev/disk4s1.
        let entities = attached["system-entities"] as? [[String: Any]] ?? []
        let devices = entities.compactMap { $0["dev-entry"] as? String }
        return try XCTUnwrap(devices.min { $0.count < $1.count }, "attached without a device")
    }

    private func hdiutil(_ arguments: [String]) throws -> (status: Int32, output: Data) {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, data)
    }
}
