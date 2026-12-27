@testable import Audio
@testable import MeetingTranscriber
@testable import Pipeline
@testable import ProtocolGen
@testable import SpeechProcessing
import XCTest

/// A file name holds at most 255 bytes, and the longest names the app makes
/// from a job add a stamp, the job's ID and a suffix to its title.
@MainActor
// swiftlint:disable:next attributes balanced_xctest_lifecycle
final class LongTitleFileNameTests: XCTestCase {
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var tmpDir: URL!

    override func setUp() async throws {
        try await super.setUp()
        tmpDir = try makeTempDirectory(prefix: "long_title")
    }

    /// It failed only when the transcript was saved, after the whole
    /// transcription, and again on every retry.
    func testAMeetingWithAVeryLongTitleGetsItsTranscriptAndNotes() async throws {
        for title in [String(repeating: "quarterly planning ", count: 14), String(repeating: "会議", count: 60)] {
            let queue = makeQueue()
            try queue.enqueue(makeJob(title: title))
            await queue.awaitProcessing()

            let job = try XCTUnwrap(queue.jobs.first)
            XCTAssertEqual(job.state, .done, job.error ?? "")
            XCTAssertEqual(job.warnings, [])
            for path in try [XCTUnwrap(job.transcriptPath), XCTUnwrap(job.protocolPath)] {
                XCTAssertTrue(FileManager.default.fileExists(atPath: path.path))
            }
        }
    }

    func testTitlesThatDifferOnlyPastTheCutKeepTheirOwnFiles() async throws {
        let shared = String(repeating: "quarterly planning ", count: 14)
        let queue = makeQueue()
        let start = Date(timeIntervalSince1970: 1_780_000_000)
        for ending in ["north", "south"] {
            var job = try makeJob(title: shared + ending)
            job.meetingStartTime = start
            queue.enqueue(job)
        }
        await queue.awaitProcessing()

        XCTAssertEqual(queue.jobs.map(\.state), [.done, .done], "test premise")
        XCTAssertEqual(Set(queue.jobs.compactMap(\.transcriptPath)).count, 2)
        XCTAssertEqual(Set(queue.jobs.compactMap(\.protocolPath)).count, 2)
    }

    // MARK: - Names

    func testTheTitleIsCutOnACharacterBoundary() {
        let id = UUID()
        let start = Date(timeIntervalSince1970: 1_780_000_000)
        func titlePart(_ title: String) -> String {
            String(SpeakerNamingStore.slug(title: title, jobID: id, startTime: start).dropFirst(14).dropLast(9))
        }
        // 3 bytes each: 32 fit into 96.
        XCTAssertEqual(titlePart(String(repeating: "会", count: 60)), String(repeating: "会", count: 32))
        // The cut falls on the separator, which must not be left at the end.
        XCTAssertEqual(titlePart(String(repeating: "a", count: 95) + " b"), String(repeating: "a", count: 95))
        // At the limit nothing is cut, and a short title keeps its exact name.
        XCTAssertEqual(titlePart(String(repeating: "a", count: 96)), String(repeating: "a", count: 96))
        XCTAssertEqual(titlePart("Standup "), "standup_")
    }

    /// 143 is the limit on the encrypted shares of some NAS systems.
    func testTheLongestNameFitsAnEncryptedShare() throws {
        let stem = try makeJob(title: String(repeating: "a", count: 300)).artifactStem
        let suffixes = [
            SpeakerNamingStore.appTrackSuffix, SpeakerNamingStore.namingJSONSuffix, SpeakerNamingStore.segmentsSuffix,
            RecordingFileSuffix.mix, RecordingSidecar.recordingFilenameSuffix,
        ]
        for suffix in suffixes {
            XCTAssertLessThanOrEqual(".\(stem)\(suffix).partial".utf8.count, 143, suffix)
        }
    }

    // MARK: - Files of earlier versions

    /// A run that saved its draft under the whole title and was interrupted
    /// writes the same files again.
    func testAJobThatSavedFilesUnderItsWholeTitleKeepsThatName() throws {
        var job = try makeJob(title: String(repeating: "a", count: 180))
        XCTAssertNotEqual(job.artifactStem, job.stemWithWholeTitle, "test premise: a new job gets the cut name")

        job.namingSlug = job.stemWithWholeTitle

        XCTAssertEqual(job.artifactStem, job.stemWithWholeTitle)
    }

    /// The draft still fitted, the longer names after it did not.
    func testAWholeTitleThatIsTooLongForSomeFilesIsNotKept() throws {
        var job = try makeJob(title: String(repeating: "a", count: 220))
        job.namingSlug = job.stemWithWholeTitle

        XCTAssertNotEqual(job.artifactStem, job.namingSlug)
    }

    /// Moved by an earlier version, which quit before the snapshot said so.
    func testAudioMovedUnderTheWholeTitleIsFoundAfterAnUpdate() {
        let staging = tmpDir.appendingPathComponent("staging")
        let recordings = tmpDir.appendingPathComponent("output/recordings")
        let job = PipelineJob(
            meetingTitle: String(repeating: "a", count: 180), appName: "Teams",
            mixPath: staging.appendingPathComponent("20260304_091500_mix.wav"), appPath: nil, micPath: nil, micDelay: 0,
        )
        let moved = recordings.appendingPathComponent(job.stemWithWholeTitle + "_mix.wav")

        let paths = RelocatedAudioRepoint.plan(for: job, stagingDir: staging, recordingsDir: recordings) { $0 == moved }

        XCTAssertEqual(paths?.mix, moved)
    }

    // MARK: - Fixture

    private func makeQueue() -> PipelineQueue {
        let engine = MockEngine()
        engine.segmentsToReturn = [TimestampedSegment(start: 0, end: 5, text: "Hello")]
        return PipelineQueue(
            engine: engine, diarizationFactory: { MockDiarization() }, protocolGeneratorFactory: { MockProtocolGen() },
            outputDir: tmpDir.appendingPathComponent("output"), logDir: tmpDir,
            stagingDir: tmpDir.appendingPathComponent("staging"), inFlightRuns: InFlightRunRegistry(),
        )
    }

    private func makeJob(title: String) throws -> PipelineJob {
        try PipelineJob(
            meetingTitle: title, appName: "File", mixPath: createTestAudioFile(in: tmpDir),
            appPath: nil, micPath: nil, micDelay: 0,
        )
    }
}
