import os
@testable import Pipeline
@testable import ProtocolGen
@testable import SpeechProcessing
import XCTest

/// Confirming names after the run rewrites the transcript and then deletes the
/// naming sidecar; accepting the automatic names deletes it too. From there on
/// the job list on disk is the only place that has the names the notes are
/// tagged with, so they have to be in it first.
@MainActor
final class LateConfirmNamesOnDiskTests: XCTestCase {
    // swiftlint:disable:previous balanced_xctest_lifecycle
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var tmpDir: URL!

    override func setUp() async throws {
        try await super.setUp()
        tmpDir = try makeTempDirectory(prefix: "late-confirm-names")
    }

    /// Writes the job list like the app does. A write that carries speaker
    /// names is counted, waits until `release`, and then notes whether the
    /// naming sidecar was still there.
    private final class NamesWriter: Sendable {
        private struct State {
            var arrived = 0
            var sidecarThere: [Bool] = []
        }

        private let state = OSAllocatedUnfairLock(initialState: State())
        private let gate = DispatchSemaphore(value: 0)
        private let recordings: URL

        init(recordings: URL) {
            self.recordings = recordings
        }

        var arrived: Int {
            state.withLock(\.arrived)
        }

        var sidecarThere: [Bool] {
            state.withLock(\.sidecarThere)
        }

        func release() {
            gate.signal()
        }

        func write(_ jobs: [PipelineJob], to dir: URL) throws {
            guard let job = jobs.first(where: { $0.notesSpeakerNames != nil }), let slug = job.namingSlug else {
                try PipelineSnapshot.save(jobs, to: dir)
                return
            }
            state.withLock { $0.arrived += 1 }
            gate.wait()
            // Passed on, so the writes after the first do not wait again.
            gate.signal()
            try PipelineSnapshot.save(jobs, to: dir)
            let sidecar = recordings.appendingPathComponent("\(slug)\(SpeakerNamingStore.namingJSONSuffix)")
            let there = FileManager.default.fileExists(atPath: sidecar.path)
            state.withLock { $0.sidecarThere.append(there) }
        }
    }

    /// A queue whose only job waits for its names, and that job.
    private func makePendingJob(
        writer: NamesWriter, generator: MockProtocolGen,
    ) async throws -> (queue: PipelineQueue, job: PipelineJob) {
        let engine = MockEngine()
        engine.segmentsToReturn = [TimestampedSegment(start: 0, end: 5, text: "Hello everyone")]
        let diarization = MockDiarization()
        diarization.resultToReturn = DiarizationResult(
            segments: [.init(start: 0, end: 5, speaker: "SPEAKER_0")], speakingTimes: ["SPEAKER_0": 5],
            autoNames: [:], embeddings: ["SPEAKER_0": [1, 0, 0]],
        )
        let queue = PipelineQueue(
            engine: engine, diarizationFactory: { diarization }, protocolGeneratorFactory: { generator },
            outputDir: tmpDir, logDir: tmpDir, stagingDir: tmpDir.appendingPathComponent("staging"), diarizeEnabled: true,
            snapshotWriter: { try writer.write($0, to: $1) }, inFlightRuns: InFlightRunRegistry(),
        )
        try queue.enqueue(PipelineJob(
            meetingTitle: "Sync", appName: "Teams",
            mixPath: createTestAudioFile(in: tmpDir), appPath: nil, micPath: nil, micDelay: 0,
        ))
        await queue.awaitProcessing()
        let job = try XCTUnwrap(queue.jobs.first)
        XCTAssertEqual(job.state, .speakerNamingPending, "test premise: it asks for the names")
        return (queue, job)
    }

    private func makeWriter() -> NamesWriter {
        let writer = NamesWriter(recordings: tmpDir.appendingPathComponent("recordings"))
        addTeardownBlock { writer.release() }
        return writer
    }

    func testTheNamesAreOnDiskBeforeTheNamingSidecarGoes() async throws {
        let writer = makeWriter()
        let (queue, job) = try await makePendingJob(writer: writer, generator: MockProtocolGen())

        queue.completeSpeakerNaming(jobID: job.id, result: .confirmed(["SPEAKER_0": "Speaker B"]))
        await waitFor(writer.arrived == 1)
        writer.release()
        await waitFor(queue.jobs.first?.state == .done)
        await queue.awaitSnapshotFlush()

        XCTAssertTrue(writer.sidecarThere.first ?? false, "the sidecar went before the names were on disk")
        XCTAssertTrue(try String(contentsOf: XCTUnwrap(job.transcriptPath), encoding: .utf8).contains("Speaker B"))
    }

    /// The same for a skip, which leaves the dialog at once all the same.
    func testASkipLeavesTheSidecarUntilTheNamesAreOnDisk() async throws {
        let writer = makeWriter()
        let generator = MockProtocolGen()
        let (queue, job) = try await makePendingJob(writer: writer, generator: generator)

        queue.completeSpeakerNaming(jobID: job.id, result: .skipped)
        XCTAssertEqual(queue.jobs.first?.state, .generatingProtocol)
        XCTAssertNil(queue.naming.speakerNamingDataByJob[job.id])
        await waitFor(writer.arrived == 1)
        writer.release()
        await waitFor(queue.jobs.first?.state == .done)
        await queue.awaitSnapshotFlush()

        XCTAssertTrue(writer.sidecarThere.first ?? false, "the sidecar went before the names were on disk")
        XCTAssertTrue(generator.generateCalled)
        let slug = try XCTUnwrap(job.namingSlug)
        XCTAssertFalse(SpeakerNamingStore(outputDir: tmpDir).hasNamingData(slug: slug), "the sidecar goes in the end")
    }

    /// A job cancelled while a skip waits gets no protocol, and the skip
    /// deletes nothing any more: the cancel already cleaned up.
    func testASkippedJobCancelledDuringTheWaitGetsNoProtocol() async throws {
        let writer = makeWriter()
        let generator = MockProtocolGen()
        let (queue, job) = try await makePendingJob(writer: writer, generator: generator)

        queue.completeSpeakerNaming(jobID: job.id, result: .skipped)
        await waitFor(writer.arrived == 1)
        XCTAssertEqual(writer.arrived, 1, "test premise: the names are being written")
        let work = try XCTUnwrap(queue.naming.lateWork[job.id]?.values.first, "test premise: the skip is waiting")
        queue.cancelJob(id: job.id)
        let slug = try XCTUnwrap(job.namingSlug)
        let later = tmpDir.appendingPathComponent("recordings/\(slug)\(SpeakerNamingStore.namingJSONSuffix)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: later.path), "test premise: the cancel deleted it")
        try Data([0]).write(to: later)
        await work.value

        XCTAssertFalse(generator.generateCalled)
        XCTAssertTrue(FileManager.default.fileExists(atPath: later.path))
    }

    /// The wait is a suspension: a job cancelled in it is left alone.
    func testAJobCancelledDuringTheWaitKeepsItsTranscript() async throws {
        let writer = makeWriter()
        let generator = MockProtocolGen()
        let (queue, job) = try await makePendingJob(writer: writer, generator: generator)
        let transcriptPath = try XCTUnwrap(job.transcriptPath)
        let before = try String(contentsOf: transcriptPath, encoding: .utf8)

        queue.completeSpeakerNaming(jobID: job.id, result: .confirmed(["SPEAKER_0": "Speaker B"]))
        await waitFor(writer.arrived == 1)
        XCTAssertEqual(writer.arrived, 1, "test premise: the names are being written")
        let work = try XCTUnwrap(queue.naming.lateWork[job.id]?.values.first, "test premise: the confirm is waiting")
        queue.cancelJob(id: job.id)
        await work.value

        XCTAssertEqual(try String(contentsOf: transcriptPath, encoding: .utf8), before)
        XCTAssertFalse(generator.generateCalled)
    }

    /// A write that never returns delays the names, it does not hold them back.
    func testAWriteThatHangsDoesNotHoldTheConfirm() async throws {
        let writer = makeWriter()
        let generator = MockProtocolGen()
        let (queue, job) = try await makePendingJob(writer: writer, generator: generator)

        queue.completeSpeakerNaming(jobID: job.id, result: .confirmed(["SPEAKER_0": "Speaker B"]))
        await waitFor(queue.jobs.first?.state == .done, timeout: .seconds(10))

        XCTAssertEqual(writer.sidecarThere, [], "test premise: the write still hangs")
        XCTAssertTrue(generator.generateCalled)
    }
}
