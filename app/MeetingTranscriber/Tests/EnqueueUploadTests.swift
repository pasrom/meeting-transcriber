@testable import MeetingTranscriber
@testable import Pipeline
@testable import SpeechProcessing
import XCTest

/// `PipelineController.enqueueUpload`, the queue side of an upload ID: one
/// single-source job with the upload's title, never paired, and none at all
/// where the queue could not run it.
@MainActor
final class EnqueueUploadTests: XCTestCase {
    private func activatedController(engine: @escaping () -> MockEngine = { MockEngine() }) throws -> PipelineController {
        try makeActivatedPipelineController(engine: engine)
    }

    private func file(named name: String, in controller: PipelineController, decodable: Bool = false) throws -> URL {
        let dir = controller.queueEnvironment.uploadsDir
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name)
        if decodable {
            try FileManager.default.moveItem(at: createTestAudioFile(in: dir), to: url)
        } else {
            try Data("RIFF".utf8).write(to: url)
        }
        return url
    }

    /// Without an engine the queue cannot run a job, so none is created.
    func testWithoutAnEngineNothingIsEnqueued() throws {
        let controller = try makeIsolatedPipelineController()
        let upload = try file(named: String(repeating: "a", count: 32) + ".wav", in: controller)

        XCTAssertNil(controller.enqueueUpload(upload, uploadID: "a", title: "Standup", autoSkipNaming: true))
        XCTAssertTrue(controller.queue.jobs.isEmpty)
    }

    func testTheJobCarriesTheTitleAndTheNamingChoice() throws {
        let controller = try activatedController()
        let upload = try file(named: String(repeating: "b", count: 32) + ".m4a", in: controller)

        let id = try XCTUnwrap(controller.enqueueUpload(upload, uploadID: String(repeating: "b", count: 32), title: "Weekly Sync", autoSkipNaming: true))

        let job = try XCTUnwrap(controller.queue.jobs.first { $0.id == id })
        XCTAssertEqual(job.meetingTitle, "Weekly Sync")
        XCTAssertEqual(job.autoSkipNaming ?? false, true, "the naming choice was not passed on")
        XCTAssertEqual(job.mixPath, upload)
        XCTAssertEqual(job.uploadID, String(repeating: "b", count: 32), "the job does not own its upload")
    }

    /// The one place a job gets its upload: a job enqueued here deletes the
    /// file once done, where the same file imported by path stays
    /// (`UploadOwnershipTests`).
    func testAnUploadJobDeletesItsFileOnceDone() async throws {
        let controller = try activatedController {
            let engine = MockEngine()
            engine.segmentsToReturn = [TimestampedSegment(start: 0, end: 5, text: "Hello")]
            return engine
        }
        let upload = try file(named: String(repeating: "c", count: 32) + ".wav", in: controller, decodable: true)

        let id = try XCTUnwrap(controller.enqueueUpload(upload, uploadID: String(repeating: "c", count: 32), title: "x", autoSkipNaming: true))
        await controller.queue.awaitProcessing()

        XCTAssertEqual(controller.queue.jobs.first { $0.id == id }?.state, .done, "test premise: the job finished")
        XCTAssertFalse(FileManager.default.fileExists(atPath: upload.path), "the upload outlived its job")
    }

    /// A name the paired-import resolver would read as one track of a
    /// recording still gives one single-source job: uploads are never paired.
    func testAnAppTrackNameIsStillASingleSourceJob() throws {
        let controller = try activatedController()
        let upload = try file(named: "x_app.wav", in: controller)

        let id = try XCTUnwrap(controller.enqueueUpload(upload, uploadID: "x", title: "x", autoSkipNaming: false))

        let job = try XCTUnwrap(controller.queue.jobs.first { $0.id == id })
        XCTAssertEqual(job.mixPath, upload)
        XCTAssertNil(job.appPath)
        XCTAssertNil(job.micPath)
    }
}
