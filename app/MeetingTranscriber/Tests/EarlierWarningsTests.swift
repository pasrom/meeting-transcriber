@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline
@testable import ProtocolGen
import XCTest

/// Jobs saved by a version whose Settings had an Output pane carry warnings
/// that name it. Each warning has to go once its cause is gone.
@MainActor
final class EarlierWarningsTests: XCTestCase {
    private let noProvider = "Choose a meeting notes provider in Settings → Output to make the meeting notes"
    private let noDatabase = "Notion export skipped: add an API token and choose a database in Settings → Output"

    /// A finished job as the earlier version left it: notes still to be made.
    private func restoredQueue(
        warnings: [String], notion: @escaping @MainActor () -> NotionExportResolution = { .disabled },
    ) throws -> (PipelineQueue, UUID) {
        let dir = try makeTempDirectory(prefix: "earlier-warnings")
        let audio = dir.appendingPathComponent("20261030_0900_standup_mix.wav")
        try Data("RIFF".utf8).write(to: audio)
        let transcript = dir.appendingPathComponent("20261030_0900_standup.txt")
        try "[00:00] Speaker A: Hello".write(to: transcript, atomically: true, encoding: .utf8)
        var job = PipelineJob(
            meetingTitle: "Standup", appName: "Zoom", mixPath: audio, appPath: nil, micPath: nil, micDelay: 0,
        )
        job.state = .done
        job.transcriptPath = transcript
        job.notesFailure = .noProvider
        job.warnings = warnings
        try PipelineSnapshot.save([job], to: dir)

        let queue = PipelineQueue(
            engine: MockEngine(), diarizationFactory: { MockDiarization() },
            protocolGeneratorFactory: { MockProtocolGen() }, outputDir: dir, logDir: dir,
            notionExportConfigurationProvider: notion,
        )
        queue.loadSnapshot()
        return (queue, job.id)
    }

    func testNotesMadeAfterTheUpdateClearTheOldProviderWarning() async throws {
        let (queue, id) = try restoredQueue(warnings: [noProvider, "Unrelated"])
        XCTAssertEqual(queue.jobs.first?.warnings, [PipelineQueue.notesRetryNoProviderWarning, "Unrelated"])

        queue.retryMeetingNotes(id: id)
        await queue.awaitProcessing()

        let job = try XCTUnwrap(queue.jobs.first)
        XCTAssertNil(job.notesFailure)
        XCTAssertEqual(job.warnings, ["Unrelated"])
    }

    func testAnExportAfterTheUpdateClearsTheOldNotionWarning() async throws {
        let (queue, id) = try restoredQueue(warnings: [noDatabase, "Unrelated"]) {
            .ready(NotionExportConfiguration(exporter: RetentionNotionExporter(fail: false), databaseID: "database-1"))
        }

        queue.retryMeetingNotes(id: id)
        await queue.awaitProcessing()
        await queue.awaitNotionExports()

        let job = try XCTUnwrap(queue.jobs.first)
        XCTAssertEqual(job.notionExportStatus, .completed)
        XCTAssertEqual(job.warnings, ["Unrelated"])
    }
}
