@testable import Pipeline
@testable import ProtocolGen
@testable import SpeechProcessing
import XCTest

/// "Add YAML frontmatter" writes the block into the local notes file only: the
/// Notion page gets the notes without it, on the first export and on a retry
/// that reads the notes back from that file.
@MainActor
final class NotesFrontmatterPipelineTests: XCTestCase {
    // swiftlint:disable:previous balanced_xctest_lifecycle
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var tmpDir: URL!
    /// 2026-12-01 14:05 UTC.
    private let start = Date(timeIntervalSince1970: 1_796_133_900)

    private actor MarkdownCapturingNotionExporter: NotionExporting {
        private(set) var markdowns: [String] = []
        private var failures: Int

        init(failures: Int = 0) {
            self.failures = failures
        }

        struct ExportFailure: Error {}

        func exportMeeting( // swiftlint:disable:this function_parameter_count
            title _: String, date _: Date?, tags _: [String], markdown: String,
            transcript _: String?, existingPageID _: String?,
            onPageCreated _: @Sendable (NotionPageResult) async -> Void,
        ) throws -> NotionPageResult {
            markdowns.append(markdown)
            if failures > 0 {
                failures -= 1
                throw ExportFailure()
            }
            return NotionPageResult(pageID: "page-1", url: "https://www.notion.so/page-1")
        }
    }

    override func setUp() async throws {
        try await super.setUp()
        tmpDir = try makeTempDirectory(prefix: "notes-frontmatter-pipeline")
    }

    private struct FixedNotesGenerator: ProtocolGenerating {
        let notes: String

        func generate(
            transcript _: String, title _: String?, diarized _: Bool, meetingStartTime _: Date?, instructions _: ProtocolInstructions,
        ) -> String {
            notes
        }
    }

    private func makeQueue(
        exporter: MarkdownCapturingNotionExporter, generator: any ProtocolGenerating = MockProtocolGen(),
        settingIsOn: Bool = false,
    ) -> PipelineQueue {
        let engine = MockEngine()
        engine.segmentsToReturn = [TimestampedSegment(start: 0, end: 5, text: "Hello everyone")]
        let configuration = NotionExportConfiguration(exporter: exporter, databaseID: "database-1")
        return PipelineQueue(
            engine: engine,
            diarizationFactory: { MockDiarization() },
            protocolGeneratorFactory: { generator },
            outputDir: tmpDir,
            logDir: tmpDir,
            stagingDir: tmpDir.appendingPathComponent("staging"),
            transcriptOutputOptionsProvider: {
                TranscriptOutputOptions(
                    includeFullTranscriptInProtocol: true, saveRawTranscriptSeparately: true,
                    useAITitleForFilenames: false, addFrontmatterToNotes: settingIsOn,
                )
            },
            notionExportConfigurationProvider: { .ready(configuration) },
            inFlightRuns: InFlightRunRegistry(),
        )
    }

    private func runJob(
        frontmatter: Bool, exporter: MarkdownCapturingNotionExporter,
    ) async throws -> (PipelineQueue, PipelineJob) {
        let queue = makeQueue(exporter: exporter)
        try queue.enqueue(PipelineJob(
            meetingTitle: "Sync", appName: "Teams",
            mixPath: createTestAudioFile(in: tmpDir), appPath: nil, micPath: nil, micDelay: 0,
            meetingStartTime: start, addFrontmatterToNotes: frontmatter ? true : nil,
        ))
        await queue.awaitProcessing()
        await queue.awaitNotionExports()
        let job = try XCTUnwrap(queue.jobs.first)
        XCTAssertEqual(job.state, .done, "test premise: the job made its notes")
        return (queue, job)
    }

    private func savedNotes(of job: PipelineJob) throws -> String {
        try String(contentsOf: XCTUnwrap(job.protocolPath), encoding: .utf8)
    }

    func testTheNotesFileStartsWithTheFrontmatterWhenTheSettingIsOn() async throws {
        let exporter = MarkdownCapturingNotionExporter()
        let (_, job) = try await runJob(frontmatter: true, exporter: exporter)

        let expected = try XCTUnwrap(
            MeetingNotesFrontmatter(start: start, durationSeconds: 0.5, app: "Teams", speakers: []).block(),
        )
        XCTAssertTrue(try savedNotes(of: job).hasPrefix(expected + "# Meeting Protocol - "))
        let markdowns = await exporter.markdowns
        XCTAssertEqual(markdowns.count, 1)
        XCTAssertTrue(markdowns.allSatisfy { $0.hasPrefix("# Meeting Protocol - ") }, "\(markdowns)")
    }

    func testTheFrontmatterListsTheSpeakersTheNotesWereMadeWith() async throws {
        let (queue, job) = try await runJob(frontmatter: true, exporter: MarkdownCapturingNotionExporter())

        try await queue.generateProtocol(
            jobID: job.id, transcript: "Hello everyone", title: "Sync",
            protocolsDir: XCTUnwrap(job.protocolPath).deletingLastPathComponent(),
            speakerNames: ["Speaker B", "SPEAKER_1", "Speaker A"], transcriptIsTheOutputWithoutAProvider: false,
        )

        let notes = try savedNotes(of: XCTUnwrap(queue.jobs.first))
        XCTAssertTrue(notes.contains("speakers:\n  - \"Speaker A\"\n  - \"Speaker B\"\n---\n"), notes)
    }

    /// The stamp in the name of an import's transcript is the time of import.
    func testNotesFromAPickedTranscriptTakeNoStartFromItsName() async {
        var job = PipelineJob(
            meetingTitle: "20261201_1405_sync", appName: "Transcript", mixPath: nil, appPath: nil, micPath: nil,
            micDelay: 0, meetingStartTime: start,
        )
        job.notesBasename = "20261201_1405_sync"

        let block = await MeetingNotesFrontmatter(job: job, speakerNames: []).block()

        XCTAssertNil(block)
    }

    func testTheNotesFileHasNoFrontmatterByDefault() async throws {
        let (_, job) = try await runJob(frontmatter: false, exporter: MarkdownCapturingNotionExporter())

        XCTAssertTrue(try savedNotes(of: job).hasPrefix("# Meeting Protocol - "))
    }

    func testARetriedExportLeavesTheFrontmatterOut() async throws {
        let exporter = MarkdownCapturingNotionExporter(failures: 1)
        let (queue, job) = try await runJob(frontmatter: true, exporter: exporter)
        XCTAssertEqual(job.notionExportStatus, .failed, "test premise: the first export failed")
        XCTAssertTrue(try savedNotes(of: job).hasPrefix("---\n"), "test premise: the backup has the frontmatter")

        let retried = await queue.retryNotionExport(id: job.id)

        XCTAssertTrue(retried)
        let markdowns = await exporter.markdowns
        XCTAssertEqual(markdowns.count, 2)
        XCTAssertTrue(markdowns.allSatisfy { $0.hasPrefix("# Meeting Protocol - ") }, "\(markdowns)")
    }

    /// With no key known the app writes no block, so a `---` at the top is the
    /// model's, and what follows it belongs to the notes.
    func testARetriedExportKeepsABlockTheAppDidNotWrite() async throws {
        let written = "---\nstatus: draft\n---\n\n# Weekly Sync\n\nDecisions"
        let exporter = MarkdownCapturingNotionExporter(failures: 1)
        let queue = makeQueue(exporter: exporter, generator: FixedNotesGenerator(notes: written), settingIsOn: true)
        let transcript = tmpDir.appendingPathComponent("20261201_1405_sync.txt")
        try "[Me] Hello".write(to: transcript, atomically: true, encoding: .utf8)
        queue.enqueueNotes(fromTranscripts: [transcript])
        await queue.awaitProcessing()
        await queue.awaitNotionExports()
        let job = try XCTUnwrap(queue.jobs.first)
        XCTAssertTrue(try XCTUnwrap(job.addFrontmatterToNotes), "test premise: the setting is on for the job")
        XCTAssertTrue(try savedNotes(of: job).hasPrefix(written), "test premise: the app wrote no block")

        let retried = await queue.retryNotionExport(id: job.id)

        XCTAssertTrue(retried)
        let markdowns = await exporter.markdowns
        XCTAssertEqual(markdowns.count, 2)
        XCTAssertTrue(markdowns.allSatisfy { $0.hasPrefix(written) }, "\(markdowns)")
    }
}
