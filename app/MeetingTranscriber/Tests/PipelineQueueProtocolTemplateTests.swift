@testable import MeetingTranscriber
import XCTest

/// A job's meeting-notes template, from the moment the queue admits it to the
/// instructions the generator receives. Every queue reads templates from a
/// temp folder, never the real Application Support.
@MainActor
final class PipelineQueueProtocolTemplateTests: XCTestCase {
    // swiftlint:disable:previous balanced_xctest_lifecycle
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var tmpDir: URL!
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var store: ProtocolTemplateStore!
    /// What the settings name as the default template right now.
    private var currentDefault: ProtocolTemplateID = .builtIn

    private let boardText = "Board template in {LANGUAGE}."

    override func setUp() async throws {
        try await super.setUp()
        tmpDir = try makeTempDirectory(prefix: "pipeline-protocol-template")
        store = ProtocolTemplateStore(directory: tmpDir.appendingPathComponent("templates", isDirectory: true))
        try store.create(name: "Board")
        try boardText.write(to: store.fileURL(named: "Board"), atomically: true, encoding: .utf8)
    }

    private func makeEngine() -> MockEngine {
        let engine = MockEngine()
        engine.segmentsToReturn = [TimestampedSegment(start: 0, end: 5, text: "Hello everyone")]
        return engine
    }

    private func makeQueue(
        engine: MockEngine, protocolGen: MockProtocolGen, store: ProtocolTemplateStore? = nil,
    ) -> PipelineQueue {
        PipelineQueue(
            engine: engine,
            diarizationFactory: { MockDiarization() },
            protocolGeneratorFactory: { protocolGen },
            outputDir: tmpDir,
            logDir: tmpDir,
            stagingDir: tmpDir.appendingPathComponent("staging"),
            defaultProtocolTemplateProvider: { self.currentDefault },
            protocolTemplateStore: store ?? self.store,
            inFlightRuns: InFlightRunRegistry(),
        )
    }

    private func makeJob(template: ProtocolTemplateID?) throws -> PipelineJob {
        try PipelineJob(
            meetingTitle: "Board meeting", appName: "Teams",
            mixPath: createTestAudioFile(in: tmpDir), appPath: nil, micPath: nil, micDelay: 0,
            protocolTemplate: template,
        )
    }

    private var builtIn: ProtocolInstructions {
        ProtocolInstructions(template: ProtocolGenerator.protocolPrompt)
    }

    // MARK: - From enqueue to the generator

    func testAJobsTemplateReachesTheGenerator() async throws {
        let protocolGen = MockProtocolGen()
        let queue = makeQueue(engine: makeEngine(), protocolGen: protocolGen)

        try queue.enqueue(makeJob(template: .file(name: "Board")))
        await queue.awaitProcessing()

        XCTAssertEqual(protocolGen.capturedInstructions, ProtocolInstructions(template: boardText))
        XCTAssertEqual(queue.jobs.first?.state, .done)
        XCTAssertEqual(queue.jobs.first?.warnings, [])
    }

    /// A queue built without a templates folder reads the one beside its log
    /// folder, like everything else it keeps, never the app's own folder.
    func testAQueueWithoutAStoreReadsTemplatesBesideItsLogFolder() async throws {
        let besideLogs = ProtocolTemplateStore(directory: tmpDir.appendingPathComponent("Protocol Templates"))
        try besideLogs.create(name: "Beside")
        try "Beside the logs in {LANGUAGE}.".write(to: besideLogs.fileURL(named: "Beside"), atomically: true, encoding: .utf8)
        let protocolGen = MockProtocolGen()
        let queue = PipelineQueue(
            engine: makeEngine(),
            diarizationFactory: { MockDiarization() },
            protocolGeneratorFactory: { protocolGen },
            outputDir: tmpDir,
            logDir: tmpDir,
            stagingDir: tmpDir.appendingPathComponent("staging"),
            inFlightRuns: InFlightRunRegistry(),
        )

        try queue.enqueue(makeJob(template: .file(name: "Beside")))
        await queue.awaitProcessing()

        XCTAssertEqual(queue.protocolTemplateStore.directory.path, besideLogs.directory.path)
        let placeholder = PipelineQueue(logDir: tmpDir, inFlightRuns: InFlightRunRegistry())
        XCTAssertEqual(placeholder.protocolTemplateStore.directory.path, besideLogs.directory.path)
        XCTAssertEqual(protocolGen.capturedInstructions, ProtocolInstructions(template: "Beside the logs in {LANGUAGE}."))
        XCTAssertEqual(queue.jobs.first?.warnings, [])
    }

    func testTheDefaultIsFixedWhenTheJobIsQueued() async throws {
        let protocolGen = MockProtocolGen()
        let queue = makeQueue(engine: makeEngine(), protocolGen: protocolGen)
        currentDefault = .file(name: "Board")

        try queue.enqueue(makeJob(template: nil))
        currentDefault = .builtIn
        await queue.awaitProcessing()

        XCTAssertEqual(queue.jobs.first?.protocolTemplate, .file(name: "Board"))
        XCTAssertEqual(protocolGen.capturedInstructions, ProtocolInstructions(template: boardText))
    }

    func testARetriedJobKeepsItsTemplate() async throws {
        let engine = makeEngine()
        engine.shouldThrow = true
        let protocolGen = MockProtocolGen()
        let queue = makeQueue(engine: engine, protocolGen: protocolGen)
        let job = try makeJob(template: .file(name: "Board"))
        queue.enqueue(job)
        await queue.awaitProcessing()
        XCTAssertEqual(queue.jobs.first?.state, .error, "test premise: the first run failed")

        engine.shouldThrow = false
        XCTAssertTrue(queue.retryJob(id: job.id))
        await queue.awaitProcessing()

        XCTAssertEqual(queue.jobs.first?.state, .done)
        XCTAssertEqual(protocolGen.capturedInstructions, ProtocolInstructions(template: boardText))
    }

    /// The template file is read off the main actor, as the prompt file was
    /// before templates: a file on a slow volume must not hold the app.
    func testTheTemplateIsReadOffTheMainActor() async throws {
        let readOnMain = ManagedFlag()
        let recording = ProtocolTemplateStore(directory: store.directory) { url in
            if Thread.isMainThread { readOnMain.set() }
            return try? String(contentsOf: url, encoding: .utf8)
        }
        let protocolGen = MockProtocolGen()
        let queue = makeQueue(engine: makeEngine(), protocolGen: protocolGen, store: recording)

        try queue.enqueue(makeJob(template: .file(name: "Board")))
        await queue.awaitProcessing()

        XCTAssertEqual(protocolGen.capturedInstructions, ProtocolInstructions(template: boardText), "test premise: read")
        XCTAssertFalse(readOnMain.isSet, "the template was read on the main thread")
    }

    // MARK: - Falling back

    func testAMissingOrBlankTemplateFallsBackToTheBuiltInWithAWarning() async throws {
        try " \n\t\n".write(to: store.fileURL(named: "Blank"), atomically: true, encoding: .utf8)
        for name in ["Gone", "Blank"] {
            let protocolGen = MockProtocolGen()
            let queue = makeQueue(engine: makeEngine(), protocolGen: protocolGen)

            try queue.enqueue(makeJob(template: .file(name: name)))
            await queue.awaitProcessing()

            let job = try XCTUnwrap(queue.jobs.first)
            XCTAssertEqual(job.state, .done, name)
            XCTAssertEqual(protocolGen.capturedInstructions, builtIn, name)
            XCTAssertEqual(
                job.warnings,
                ["Meeting notes template \"\(name)\" was not found or is empty, so the built-in template was used"],
                name,
            )
        }
    }

    /// A default whose file was renamed or removed in Finder is stamped by its
    /// name, so the job that falls back to the built-in one says so.
    func testADefaultWhoseFileIsGoneWarnsOnTheJob() async throws {
        let protocolGen = MockProtocolGen()
        let queue = makeQueue(engine: makeEngine(), protocolGen: protocolGen)
        currentDefault = .file(name: "Gone")

        try queue.enqueue(makeJob(template: nil))
        await queue.awaitProcessing()

        let job = try XCTUnwrap(queue.jobs.first)
        XCTAssertEqual(job.protocolTemplate, .file(name: "Gone"))
        XCTAssertEqual(protocolGen.capturedInstructions, builtIn)
        XCTAssertEqual(
            job.warnings,
            ["Meeting notes template \"Gone\" was not found or is empty, so the built-in template was used"],
        )
    }

    /// A notes retry reads its template again: one deleted since the failed
    /// attempt falls back with the warning, and the notes are still made, so
    /// the fallback is no notes failure and nothing waits for another retry.
    func testANotesRetryAfterItsTemplateWasDeletedUsesTheBuiltInWithAWarning() async throws {
        let protocolGen = MockProtocolGen()
        protocolGen.shouldThrow = true
        let queue = makeQueue(engine: makeEngine(), protocolGen: protocolGen)
        let job = try makeJob(template: .file(name: "Board"))
        queue.enqueue(job)
        await queue.awaitProcessing()
        XCTAssertNotNil(queue.jobs.first?.notesFailure, "test premise: the first notes failed")

        try FileManager.default.removeItem(at: store.fileURL(named: "Board"))
        protocolGen.shouldThrow = false
        XCTAssertTrue(queue.retryMeetingNotes(id: job.id))
        await queue.awaitProcessing()

        let retried = try XCTUnwrap(queue.jobs.first)
        XCTAssertEqual(protocolGen.capturedInstructions, builtIn)
        XCTAssertEqual(
            retried.warnings,
            ["Meeting notes template \"Board\" was not found or is empty, so the built-in template was used"],
        )
        XCTAssertNil(retried.notesFailure)
        XCTAssertTrue(retried.hasSavedProtocol)
        XCTAssertFalse(retried.hasRetryableMeetingNotes)
    }

    /// A run that fell back and failed made no notes from the built-in
    /// template, so nothing says it was used.
    func testARunThatFallsBackAndFailsLeavesNoFallbackWarning() async throws {
        let protocolGen = MockProtocolGen()
        protocolGen.shouldThrow = true
        let queue = makeQueue(engine: makeEngine(), protocolGen: protocolGen)
        try queue.enqueue(makeJob(template: .file(name: "Gone")))
        await queue.awaitProcessing()

        let job = try XCTUnwrap(queue.jobs.first)
        XCTAssertNotNil(job.notesFailure, "test premise: the notes failed")
        XCTAssertEqual(protocolGen.capturedInstructions, builtIn, "test premise: the run fell back")
        XCTAssertFalse(job.warnings.contains(ProtocolTemplateStore.fallbackWarning(for: .file(name: "Gone"))), "\(job.warnings)")
    }

    /// The other direction: the notes there came from the fallback, the file
    /// came back, and a later run made and saved notes from it. The warning
    /// described the earlier notes only, so the job must not keep it.
    func testALaterRunWithTheTemplateBackDropsTheFallbackWarning() async throws {
        let protocolGen = MockProtocolGen()
        let queue = makeQueue(engine: makeEngine(), protocolGen: protocolGen)
        let job = try makeJob(template: .file(name: "Gone"))
        queue.enqueue(job)
        await queue.awaitProcessing()
        let fallback = ProtocolTemplateStore.fallbackWarning(for: .file(name: "Gone"))
        XCTAssertEqual(queue.jobs.first?.warnings.contains(fallback), true, "test premise: the first notes fell back")

        try "Gone is back in {LANGUAGE}.".write(to: store.fileURL(named: "Gone"), atomically: true, encoding: .utf8)
        try await queue.generateProtocol(jobID: job.id, transcript: "[Speaker A] Hello", title: "Board meeting", protocolsDir: tmpDir)

        let rerun = try XCTUnwrap(queue.jobs.first)
        XCTAssertEqual(protocolGen.capturedInstructions, ProtocolInstructions(template: "Gone is back in {LANGUAGE}."))
        XCTAssertFalse(rerun.warnings.contains(fallback), "\(rerun.warnings)")
    }

    /// Notes from the fallback that cannot be saved locally but go to Notion
    /// are still notes from the built-in template, so the job says so.
    func testFallbackNotesThatOnlyReachNotionStillWarn() async throws {
        let protocolGen = MockProtocolGen()
        let configuration = NotionExportConfiguration(exporter: AcceptingNotionExporter(), databaseID: "database-1")
        let queue = PipelineQueue(
            engine: makeEngine(),
            diarizationFactory: { MockDiarization() },
            protocolGeneratorFactory: { protocolGen },
            outputDir: tmpDir,
            logDir: tmpDir,
            stagingDir: tmpDir.appendingPathComponent("staging"),
            protocolTemplateStore: store,
            notionExportConfigurationProvider: { .ready(configuration) },
            inFlightRuns: InFlightRunRegistry(),
        )
        var job = PipelineJob(
            meetingTitle: "Board meeting", appName: "Teams", mixPath: nil, appPath: nil, micPath: nil, micDelay: 0,
            protocolTemplate: .file(name: "Gone"),
        )
        job.state = .done
        queue.insertJobForTesting(job)
        let readOnly = try makeTempDirectory(prefix: "read-only-notes")
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: readOnly.path)
        addTeardownBlock { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: readOnly.path) }
        try XCTSkipIf(
            FileManager.default.isWritableFile(atPath: readOnly.path),
            "the folder is still writable here (root, or a volume that ignores permissions), so no save can fail",
        )

        try await queue.generateProtocol(jobID: job.id, transcript: "[Speaker A] Hello", title: "Board meeting", protocolsDir: readOnly)
        XCTAssertNil(queue.jobs.first?.protocolPath, "test premise: the local save failed")
        queue.startPendingNotionExport(jobID: job.id)
        await queue.awaitNotionExports()

        let warnings = queue.jobs.first?.warnings ?? []
        XCTAssertEqual(queue.jobs.first?.notionExportStatus, .completed, "test premise: the notes reached Notion")
        XCTAssertTrue(warnings.contains(ProtocolTemplateStore.fallbackWarning(for: .file(name: "Gone"))), "\(warnings)")
    }

    /// A later run that fails makes no notes, so the job keeps the notes of the
    /// run that fell back, and the warning that describes them.
    func testAFailedLaterRunKeepsTheFallbackWarningOfTheNotesThere() async throws {
        let protocolGen = MockProtocolGen()
        let queue = makeQueue(engine: makeEngine(), protocolGen: protocolGen)
        let job = try makeJob(template: .file(name: "Gone"))
        queue.enqueue(job)
        await queue.awaitProcessing()
        let fallback = ProtocolTemplateStore.fallbackWarning(for: .file(name: "Gone"))
        XCTAssertEqual(queue.jobs.first?.hasSavedProtocol, true, "test premise: the fallback made notes")

        try "Gone is back.".write(to: store.fileURL(named: "Gone"), atomically: true, encoding: .utf8)
        protocolGen.shouldThrow = true
        try await queue.generateProtocol(jobID: job.id, transcript: "[Speaker A] Hello", title: "Board meeting", protocolsDir: tmpDir)

        XCTAssertEqual(protocolGen.capturedInstructions, ProtocolInstructions(template: "Gone is back."))
        XCTAssertEqual(queue.jobs.first?.warnings.contains(fallback), true, "\(queue.jobs.first?.warnings ?? [])")
    }

    /// The model wrote notes from the restored template but they could not be
    /// saved: the earlier notes stay, and so does the warning about them.
    func testNotesFromTheTemplateThatCannotBeSavedKeepTheFallbackWarning() async throws {
        let protocolGen = MockProtocolGen()
        let queue = makeQueue(engine: makeEngine(), protocolGen: protocolGen)
        let job = try makeJob(template: .file(name: "Gone"))
        queue.enqueue(job)
        await queue.awaitProcessing()
        let fallback = ProtocolTemplateStore.fallbackWarning(for: .file(name: "Gone"))
        XCTAssertEqual(queue.jobs.first?.warnings.contains(fallback), true, "test premise: the first run fell back")

        try "Gone is back.".write(to: store.fileURL(named: "Gone"), atomically: true, encoding: .utf8)
        let readOnly = try makeTempDirectory(prefix: "read-only-notes")
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: readOnly.path)
        addTeardownBlock { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: readOnly.path) }
        try XCTSkipIf(
            FileManager.default.isWritableFile(atPath: readOnly.path),
            "the folder is still writable here (root, or a volume that ignores permissions), so no save can fail",
        )
        try await queue.generateProtocol(jobID: job.id, transcript: "[Speaker A] Hello", title: "Board meeting", protocolsDir: readOnly)

        let warnings = queue.jobs.first?.warnings ?? []
        XCTAssertEqual(protocolGen.capturedInstructions, ProtocolInstructions(template: "Gone is back."))
        XCTAssertTrue(warnings.contains { $0.hasPrefix("Protocol was generated but could not be saved") }, "test premise: \(warnings)")
        XCTAssertTrue(warnings.contains(fallback), "\(warnings)")
    }

    /// A job restored from a snapshot written before templates carries no
    /// template, and gets what it got then: the current default.
    func testAJobFromAnOlderSnapshotUsesTheCurrentDefault() async throws {
        let job = try makeJob(template: nil)
        let snapshot = try JSONEncoder().encode([job])
        let json = try XCTUnwrap(String(data: snapshot, encoding: .utf8))
        XCTAssertFalse(json.contains("protocolTemplate"), "test premise: written without the new key")
        try snapshot.write(to: tmpDir.appendingPathComponent(PipelineSnapshot.snapshotFilename))
        let protocolGen = MockProtocolGen()
        let restored = makeQueue(engine: makeEngine(), protocolGen: protocolGen)
        currentDefault = .file(name: "Board")

        restored.loadSnapshot()
        await restored.awaitProcessing()

        XCTAssertEqual(restored.jobs.first?.state, .done)
        XCTAssertEqual(protocolGen.capturedInstructions, ProtocolInstructions(template: boardText))
    }

    /// A job from an older snapshot takes the default when it is restored and
    /// keeps it on the job and in the snapshot, so its runs use that template
    /// however the default changes afterwards.
    func testAJobFromAnOlderSnapshotKeepsTheDefaultItWasRestoredWith() async throws {
        let job = try makeJob(template: nil)
        try JSONEncoder().encode([job]).write(to: tmpDir.appendingPathComponent(PipelineSnapshot.snapshotFilename))
        let protocolGen = MockProtocolGen()
        protocolGen.shouldThrow = true
        let restored = makeQueue(engine: makeEngine(), protocolGen: protocolGen)
        currentDefault = .file(name: "Board")
        restored.loadSnapshot()
        currentDefault = .builtIn
        await restored.awaitProcessing()
        await restored.awaitSnapshotFlush()
        XCTAssertEqual(protocolGen.capturedInstructions, ProtocolInstructions(template: boardText))
        XCTAssertNotNil(restored.jobs.first?.notesFailure, "test premise: the notes failed and wait for a retry")

        XCTAssertEqual(restored.jobs.first?.protocolTemplate, .file(name: "Board"))
        let saved = try XCTUnwrap(PipelineSnapshot.load(from: tmpDir)?.first { $0.id == job.id })
        XCTAssertEqual(saved.protocolTemplate, .file(name: "Board"))

        protocolGen.capturedInstructions = nil
        protocolGen.shouldThrow = false
        XCTAssertTrue(restored.retryMeetingNotes(id: job.id))
        await restored.awaitProcessing()

        XCTAssertEqual(protocolGen.capturedInstructions, ProtocolInstructions(template: boardText))
    }

    func testARecoveredOrphanIsStampedWithTheDefault() async throws {
        let recordings = tmpDir.appendingPathComponent("recordings")
        try FileManager.default.createDirectory(at: recordings, withIntermediateDirectories: true)
        try Data(repeating: 0xFF, count: 100).write(to: recordings.appendingPathComponent("20260311_100000_mix.wav"))
        let queue = PipelineQueue(
            logDir: tmpDir,
            inFlightRuns: InFlightRunRegistry(),
            defaultProtocolTemplateProvider: { .file(name: "Board") },
            protocolTemplateStore: store,
        )

        await queue.recoverOrphanedRecordings(recordingsDir: recordings)

        XCTAssertEqual(queue.jobs.map(\.protocolTemplate), [.file(name: "Board")])
    }

    // MARK: - Restore

    /// The resume after a quit during generation reads the job's own template,
    /// not the default of the next launch.
    func testTheNotesOnlyResumeUsesTheJobsTemplate() async throws {
        let first = makeQueue(engine: makeEngine(), protocolGen: MockProtocolGen())
        let job = try makeJob(template: .file(name: "Board"))
        first.enqueue(job)
        await first.awaitProcessing()
        await first.awaitSnapshotFlush()
        var interrupted = try XCTUnwrap(first.jobs.first)
        interrupted.state = .generatingProtocol
        interrupted.protocolPath = nil
        try JSONEncoder().encode([interrupted]).write(to: tmpDir.appendingPathComponent(PipelineSnapshot.snapshotFilename))

        let engine = makeEngine()
        let protocolGen = MockProtocolGen()
        let restored = makeQueue(engine: engine, protocolGen: protocolGen)
        restored.loadSnapshot()
        await restored.awaitProcessing()

        XCTAssertEqual(engine.transcribeCallCount, 0, "test premise: the restore resumed the notes only")
        XCTAssertEqual(protocolGen.capturedInstructions, ProtocolInstructions(template: boardText))
    }
}

/// A flag set from any thread.
private final class ManagedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool {
        lock.withLock { value }
    }

    func set() {
        lock.withLock { value = true }
    }
}

/// Accepts every export.
private actor AcceptingNotionExporter: NotionExporting {
    func exportMeeting( // swiftlint:disable:this function_parameter_count
        title _: String, date _: Date?, tags _: [String], markdown _: String,
        transcript _: String?, existingPageID _: String?,
        onPageCreated _: @Sendable (NotionPageResult) async -> Void,
    ) -> NotionPageResult {
        NotionPageResult(pageID: "page-1", url: "https://www.notion.so/page-1")
    }
}
