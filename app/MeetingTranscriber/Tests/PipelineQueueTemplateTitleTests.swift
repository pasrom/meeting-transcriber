@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline
@testable import ProtocolGen
@testable import SpeechProcessing
import XCTest

/// The meeting title a job takes from its notes, whatever template made them:
/// the first line starting with `# ` names the files (with "Name files with AI
/// meeting title" on) and the Notion page, as for the built-in template. Notes
/// with `##` sections only carry no title, so the files keep the date-based
/// name and the page takes the job's title. The capturing exporter is the one
/// place that reads the title the queue hands to Notion.
@MainActor
final class PipelineQueueTemplateTitleTests: XCTestCase {
    // swiftlint:disable:previous balanced_xctest_lifecycle
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var tmpDir: URL!
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var store: ProtocolTemplateStore!

    /// Records every page title it is handed; fails the first `failures` exports.
    private actor TitleCapturingNotionExporter: NotionExporting {
        private(set) var titles: [String] = []
        private var failures: Int

        init(failures: Int = 0) {
            self.failures = failures
        }

        struct ExportFailure: Error {}

        func exportMeeting( // swiftlint:disable:this function_parameter_count
            title: String, date _: Date?, tags _: [String], markdown _: String,
            transcript _: String?, existingPageID _: String?,
            onPageCreated _: @Sendable (NotionPageResult) async -> Void,
        ) throws -> NotionPageResult {
            titles.append(title)
            if failures > 0 {
                failures -= 1
                throw ExportFailure()
            }
            return NotionPageResult(pageID: "page-1", url: "https://www.notion.so/page-1")
        }
    }

    /// A template that writes sections only: no `# ` line anywhere.
    private struct SectionsOnlyProtocolGen: ProtocolGenerating {
        func generate(
            transcript _: String, title _: String?, diarized _: Bool, meetingStartTime _: Date?,
            instructions _: ProtocolInstructions,
        ) -> String {
            "## Action items\n- Speaker A sends the budget\n\n## Decisions\nShip on Friday.\n"
        }
    }

    override func setUp() async throws {
        try await super.setUp()
        tmpDir = try makeTempDirectory(prefix: "pipeline-template-title")
        store = ProtocolTemplateStore(directory: tmpDir.appendingPathComponent("templates", isDirectory: true))
        try store.create(name: "Board")
        try "Board notes in {LANGUAGE}.".write(to: store.fileURL(named: "Board"), atomically: true, encoding: .utf8)
    }

    /// A model that writes `# Meeting Protocol - Sprint Planning`, as a
    /// template made with New Template asks for.
    private func titledGenerator() -> MockProtocolGen {
        let generator = MockProtocolGen()
        generator.headingTitle = "Sprint Planning"
        return generator
    }

    private func makeQueue(
        generator: any ProtocolGenerating, exporter: TitleCapturingNotionExporter,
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
            protocolTemplateStore: store,
            notionExportConfigurationProvider: { .ready(configuration) },
            inFlightRuns: InFlightRunRegistry(),
        )
    }

    /// Runs one recorded job with `template` and the AI title switched on.
    private func runJob(
        template: ProtocolTemplateID, generator: any ProtocolGenerating, exporter: TitleCapturingNotionExporter,
    ) async throws -> (PipelineQueue, PipelineJob) {
        let queue = makeQueue(generator: generator, exporter: exporter)
        try queue.enqueue(PipelineJob(
            meetingTitle: "Board meeting", appName: "Teams",
            mixPath: createTestAudioFile(in: tmpDir), appPath: nil, micPath: nil, micDelay: 0,
            useAITitleForFilenames: true, protocolTemplate: template,
        ))
        await queue.awaitProcessing()
        await queue.awaitNotionExports()
        let job = try XCTUnwrap(queue.jobs.first)
        XCTAssertEqual(job.state, .done, "test premise: the job made its notes")
        return (queue, job)
    }

    // MARK: - A `# ` heading is the title

    func testACustomTemplatesHeadingNamesTheFilesAndThePage() async throws {
        let exporter = TitleCapturingNotionExporter()
        let (_, job) = try await runJob(template: .file(name: "Board"), generator: titledGenerator(), exporter: exporter)

        XCTAssertEqual(job.warnings, [], "test premise: the custom template ran")
        XCTAssertEqual(job.namingSlug, "sprint_planning")
        XCTAssertEqual(job.protocolPath?.lastPathComponent, "sprint_planning.md")
        let titles = await exporter.titles
        XCTAssertEqual(titles, ["Sprint Planning"])
    }

    /// The retry reads the notes back from the local backup and takes the
    /// title from them, as the first export did: after a custom template and
    /// after one that fell back to the built-in one alike.
    func testARetriedExportTitlesThePageAsTheFirstAttemptDid() async throws {
        for template in [ProtocolTemplateID.file(name: "Board"), .file(name: "Gone")] {
            let exporter = TitleCapturingNotionExporter(failures: 1)
            let (queue, job) = try await runJob(template: template, generator: titledGenerator(), exporter: exporter)
            XCTAssertEqual(job.notionExportStatus, .failed, "test premise: the first export failed")

            let retried = await queue.retryNotionExport(id: job.id)

            XCTAssertTrue(retried, "\(template)")
            let titles = await exporter.titles
            XCTAssertEqual(titles, ["Sprint Planning", "Sprint Planning"], "\(template)")
        }
    }

    /// Notes for a transcript the user picked take the page title from the
    /// notes too, also with a custom template as the default.
    func testNotesFromATranscriptTakeThePageTitleFromTheNotes() async throws {
        let exporter = TitleCapturingNotionExporter()
        let queue = PipelineQueue(
            engine: MockEngine(),
            diarizationFactory: { MockDiarization() },
            protocolGeneratorFactory: { self.titledGenerator() },
            outputDir: tmpDir,
            logDir: tmpDir,
            stagingDir: tmpDir.appendingPathComponent("staging"),
            defaultProtocolTemplateProvider: { .file(name: "Board") },
            protocolTemplateStore: store,
            notionExportConfigurationProvider: { .ready(NotionExportConfiguration(exporter: exporter, databaseID: "database-1")) },
            inFlightRuns: InFlightRunRegistry(),
        )
        let transcript = tmpDir.appendingPathComponent("standup.txt")
        try "[Speaker A] Hello everyone".write(to: transcript, atomically: true, encoding: .utf8)

        XCTAssertEqual(queue.enqueueNotes(fromTranscripts: [transcript]).queued.count, 1)
        await queue.awaitProcessing()
        await queue.awaitNotionExports()

        XCTAssertEqual(queue.jobs.first?.protocolTemplate, .file(name: "Board"), "test premise: the custom default")
        let titles = await exporter.titles
        XCTAssertEqual(titles, ["Sprint Planning"])
    }

    // MARK: - `##` sections are no title

    func testNotesWithSectionsOnlyKeepTheDateBasedNameAndTheJobsTitle() async throws {
        let exporter = TitleCapturingNotionExporter()
        let (_, job) = try await runJob(
            template: .file(name: "Board"), generator: SectionsOnlyProtocolGen(), exporter: exporter,
        )

        let slug = try XCTUnwrap(job.namingSlug)
        XCTAssertTrue(slug.hasSuffix(job.shortID), "the date-based name carries the short id: \(slug)")
        XCTAssertEqual(job.protocolPath?.lastPathComponent, "\(slug).md")
        let titles = await exporter.titles
        XCTAssertEqual(titles, ["Board meeting"])
    }
}
