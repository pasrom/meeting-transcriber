@testable import Audio
@testable import Core
@testable import MeetingTranscriber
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

    private func makeController(notifier: RecordingNotifier = RecordingNotifier()) throws -> PipelineController {
        let logDir = try makeFolder("log")
        var environment = IsolatedQueueEnvironment.make(logDir: logDir)
        environment.probeKeptRecordingCodec = { .available }
        let controller = PipelineController(
            settings: settings, notifier: notifier, queueEnvironment: environment,
            terminalJobStore: TerminalJobStore(path: logDir.appendingPathComponent("terminal_jobs.json")),
        )
        controller.activate { MockEngine() }
        return controller
    }

    /// A finished recording of 1970 in the default folder, due under any
    /// period, and with `marked` owed the conversion to FLAC.
    private func registerOldRecording(
        in controller: PipelineController, stem: String = "old", marked: Bool = false,
    ) throws -> URL {
        let root = settings.defaultOutputDir
        let mix = try makeFolder("Output/recordings").appendingPathComponent("\(stem)_mix.wav")
        try AudioMixer.saveWAV(
            samples: [Float](repeating: 0.25, count: AudioConstants.targetSampleRate),
            sampleRate: AudioConstants.targetSampleRate, url: mix,
        )
        let notes = try makeFolder("Output/protocols").appendingPathComponent("\(stem).md")
        try Data("# Protocol".utf8).write(to: notes)
        let jobID = UUID()
        let registry = controller.recordingRetention.registry
        registry.register(jobID: jobID, paths: [mix], root: root, recordedAt: Date(timeIntervalSince1970: 0))
        registry.markEligible(jobID: jobID, output: notes, at: Date())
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
