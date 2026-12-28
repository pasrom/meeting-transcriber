@testable import Audio
import AudioTapLib
@testable import Pipeline
@testable import SpeechProcessing
import XCTest

/// A queue as version 0.11 left it, read by this one. The files in
/// `Fixtures/queue_0.11` were written by the types and encoders of the v0.11.0
/// tag, with invented content and `/OUTPUT` for the output folder. They stay as
/// they are: a change that makes this test fail loses the meetings of
/// somebody who updates.
@MainActor
final class QueueSavedByAReleaseTests: XCTestCase {
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var output: URL!
    private let slug = "20261201_0930_project_sync_0b8f3c52"

    override func setUp() async throws {
        try await super.setUp()
        output = try makeTempDirectory(prefix: "queue_of_a_release")
    }

    override func tearDown() async throws {
        if let output { try? FileManager.default.removeItem(at: output) }
        try await super.tearDown()
    }

    /// Restored with its speaker data, and the saved segments still make a new
    /// transcript when the speakers are identified again.
    func testAMeetingWaitingForNamesInVersion011IsRestored() async throws {
        try place("pipeline_queue.json", in: output)
        try place("\(slug)_naming.json", in: recordings)
        try place("\(slug)_segments.json", in: recordings)
        for track in ["_16k.wav", "_app_16k.wav", "_mic_16k.wav"] {
            try FileManager.default.moveItem(at: createTestAudioFile(in: output), to: recordings.appendingPathComponent(slug + track))
        }
        try FileManager.default.createDirectory(at: output.appendingPathComponent("protocols"), withIntermediateDirectories: true)
        let queue = makeQueue()

        queue.loadSnapshot()

        let job = try XCTUnwrap(queue.pendingSpeakerNamingJobs.first)
        XCTAssertEqual(job.id, UUID(uuidString: "0B8F3C52-6D1E-4A7B-9C40-5E2D7F118A36"))
        XCTAssertEqual(job.meetingTitle, "Project Sync")
        XCTAssertEqual(job.titleOrigin, .meeting)
        XCTAssertEqual(job.appPath?.path, recordings.appendingPathComponent("\(slug)_app.wav").path)
        XCTAssertEqual(job.micPath?.path, recordings.appendingPathComponent("\(slug)_mic.wav").path)
        XCTAssertEqual(job.micDelay, 0.125)
        XCTAssertEqual(job.micMuteIntervals, [MicMuteInterval(start: 12.5, end: 20)])
        XCTAssertEqual(job.trackViability, .both)
        XCTAssertEqual(job.usedDiarizerMode, .offline)
        XCTAssertEqual(job.protocolTemplate, .builtIn)
        XCTAssertEqual(job.sidecarOutputDirs.map(\.path), [output.path])
        XCTAssertEqual(job.warnings, [])
        let naming = try XCTUnwrap(queue.speakerNamingData(forJobID: job.id))
        XCTAssertEqual(naming.mapping, ["R_SPEAKER_0": "Speaker A", "M_SPEAKER_0": "M_SPEAKER_0"])
        XCTAssertEqual(naming.embeddings["R_SPEAKER_0"], [0.25, -0.5, 1])
        XCTAssertEqual(naming.embeddings["M_SPEAKER_0"]?[1].isNaN, true)
        XCTAssertEqual(naming.tracks?.micDelay, 0.125)

        let before = naming.revision
        queue.completeSpeakerNaming(jobID: job.id, result: .rerun(.exactly(2)))
        await waitFor(queue.speakerNamingData(forJobID: job.id).map { $0.revision != before } ?? false, timeout: .seconds(10))

        let transcript = try String(contentsOf: XCTUnwrap(job.transcriptPath), encoding: .utf8)
        XCTAssertTrue(transcript.contains("The release is planned for Friday."), transcript)
        XCTAssertTrue(transcript.contains("Then I will prepare the notes."), transcript)
        XCTAssertFalse(transcript.contains("The release is planned\n"), "the echo it left out: \(transcript)")
        XCTAssertEqual(queue.jobs.first?.warnings, [])
    }

    // MARK: - Helpers

    private var recordings: URL {
        output.appendingPathComponent("recordings", isDirectory: true)
    }

    /// `JSONEncoder` writes `/` as `\/`, and the files are as it wrote them.
    private func place(_ name: String, in folder: URL) throws {
        let folderInJSON = output.absoluteURL.path.replacingOccurrences(of: "/", with: "\\/")
        let content = try String(contentsOf: fixtureURL("queue_0.11/\(name)"), encoding: .utf8)
            .replacingOccurrences(of: "\\/OUTPUT", with: folderInJSON)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(content.utf8).write(to: folder.appendingPathComponent(name))
    }

    private func makeQueue() -> PipelineQueue {
        let diarization = MockDiarization()
        diarization.resultToReturn = DiarizationResult(
            segments: [.init(start: 0, end: 9, speaker: "SPEAKER_0")], speakingTimes: ["SPEAKER_0": 9],
            autoNames: [:], embeddings: ["SPEAKER_0": [1, 0, 0]],
        )
        return PipelineQueue(
            engine: MockEngine(), diarizationFactory: { diarization }, protocolGeneratorFactory: { nil },
            outputDir: output, logDir: output, stagingDir: output.appendingPathComponent("staging"), diarizeEnabled: true,
            staleNamingMaxAge: { nil }, inFlightRuns: InFlightRunRegistry(),
        )
    }
}
