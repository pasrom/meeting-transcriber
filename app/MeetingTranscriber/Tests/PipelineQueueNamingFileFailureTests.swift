import Audio
import Foundation
@testable import MeetingTranscriber
@testable import Pipeline
@testable import SpeechProcessing
import XCTest

/// The 16 kHz tracks and the segments file are what later speaker naming
/// works from. A job that cannot store them still finishes, but says so in the
/// log, without the meeting title or a path.
@MainActor
final class PipelineQueueNamingFileFailureTests: XCTestCase {
    private func runDualSourceJob(in dir: URL) async throws -> (lines: [String], job: PipelineJob) {
        let engine = MockEngine()
        engine.segmentsToReturn = [TimestampedSegment(start: 0, end: 5, text: "Hello")]
        let diarization = MockDiarization()
        diarization.resultToReturn = DiarizationResult(
            segments: [.init(start: 0, end: 5, speaker: "SPEAKER_0")],
            speakingTimes: ["SPEAKER_0": 5], autoNames: [:], embeddings: nil,
        )
        let queue = PipelineQueue(
            engine: engine, diarizationFactory: { diarization }, protocolGeneratorFactory: { nil },
            outputDir: dir, logDir: dir, stagingDir: dir.appendingPathComponent("unused-staging"),
            diarizeEnabled: true,
        )
        let diagnostics = RecordingDiagnostics()
        queue.diagnostics = diagnostics
        let mix = try createTestAudioFile(in: dir)
        let app = dir.appendingPathComponent("in_app.wav")
        let mic = dir.appendingPathComponent("in_mic.wav")
        try FileManager.default.copyItem(at: mix, to: app)
        try FileManager.default.copyItem(at: mix, to: mic)
        queue.enqueue(PipelineJob(
            meetingTitle: "Secret Plan", appName: "Teams", mixPath: mix, appPath: app, micPath: mic, micDelay: 0,
        ))
        await queue.processNext()
        return try (diagnostics.lines.filter { $0.level == .warning }.map(\.line), XCTUnwrap(queue.jobs.first))
    }

    func testEachFileThatCannotBeStoredIsLoggedWithoutTheTitle() async throws {
        let dir = try makeTempDirectory(prefix: "naming_file_failure")
        // A file where the folder belongs: nothing can be stored in it.
        try Data().write(to: dir.appendingPathComponent("recordings"))

        let (lines, job) = try await runDualSourceJob(in: dir)

        XCTAssertEqual(lines.count, 4, "\(lines)")
        for (line, suffix) in zip(lines, ["_16k.wav", "_app_16k.wav", "_mic_16k.wav", "_segments.json"]) {
            XCTAssertTrue(
                line.hasPrefix("[\(job.shortID)] naming_file_not_stored file=\(suffix) error=NSCocoaErrorDomain "), line,
            )
            XCTAssertFalse(line.lowercased().contains("secret"), line)
            XCTAssertFalse(line.contains("/"), line)
        }
        XCTAssertEqual(job.state, .done, "the transcript does not need them")
    }

    /// The segments are the words of the meeting, like the transcript.
    func testTheSegmentsFileIsReadableByItsOwnerOnly() async throws {
        let dir = try makeTempDirectory(prefix: "naming_file_mode")

        _ = try await runDualSourceJob(in: dir)

        let recordings = dir.appendingPathComponent("recordings")
        let name = try XCTUnwrap(
            FileManager.default.contentsOfDirectory(atPath: recordings.path).first { $0.hasSuffix("_segments.json") },
        )
        let attributes = try FileManager.default.attributesOfItem(atPath: recordings.appendingPathComponent(name).path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
    }

    func testNothingIsLoggedWhenTheyAreStored() async throws {
        let dir = try makeTempDirectory(prefix: "naming_file_stored")

        let (lines, _) = try await runDualSourceJob(in: dir)

        XCTAssertEqual(lines, [])
        let stored = try FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("recordings").path)
        XCTAssertTrue(stored.contains { $0.hasSuffix("_segments.json") }, "\(stored)")
    }
}
