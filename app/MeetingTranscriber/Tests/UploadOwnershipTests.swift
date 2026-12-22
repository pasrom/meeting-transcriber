#if !APPSTORE
    @testable import Automation
    @testable import MeetingTranscriber
    @testable import Pipeline
    @testable import SpeechProcessing
    import XCTest

    /// Only a job made from an upload ID owns the file: one imported by path
    /// (the import panel, `/action/enqueueFile(s)`) never deletes anything,
    /// even when its path is a stored upload, so the upload stays usable under
    /// its ID.
    @MainActor
    final class UploadOwnershipTests: XCTestCase {
        private func controller(engine: @escaping () -> MockEngine) throws -> PipelineController {
            try makeActivatedPipelineController(engine: engine)
        }

        private static func speakingEngine() -> MockEngine {
            let engine = MockEngine()
            engine.segmentsToReturn = [TimestampedSegment(start: 0, end: 5, text: "Hello")]
            return engine
        }

        private static func failingEngine() -> MockEngine {
            let engine = speakingEngine()
            engine.shouldThrow = true
            return engine
        }

        /// A stored, unused upload in the controller's uploads folder.
        private func storedUpload(for controller: PipelineController) throws -> (store: UploadStore, id: String, file: URL) {
            let store = UploadStore(
                directory: controller.queueEnvironment.uploadsDir, ffmpegAvailable: { false }, availableCapacity: { _ in nil },
            )
            let sink = try store.admit(filename: "standup.wav", declaredLength: 4).get()
            let made = try createTestAudioFile(in: FileManager.default.temporaryDirectory)
            defer { try? FileManager.default.removeItem(at: made) }
            try sink.write(Data(contentsOf: made))
            let file = try sink.finish()
            let id = try XCTUnwrap(store.register(file, title: "standup"))
            return (store, id, file)
        }

        private func assertIntact(_ upload: (store: UploadStore, id: String, file: URL), after what: String) {
            XCTAssertTrue(FileManager.default.fileExists(atPath: upload.file.path), "a path import deleted the upload when it \(what)")
            XCTAssertEqual(upload.store.unused.map(\.id), [upload.id], "the upload left the store when a path import \(what)")
        }

        func testAPathImportOfAStoredUploadThatFinishesDeletesNothing() async throws {
            let pc = try controller(engine: Self.speakingEngine)
            let upload = try storedUpload(for: pc)

            let id = try XCTUnwrap(pc.enqueueFiles([upload.file]).first)
            await pc.queue.awaitProcessing()

            XCTAssertEqual(pc.queue.jobs.first { $0.id == id }?.state, .done, "test premise: the job finished")
            assertIntact(upload, after: "finished")
        }

        func testAPathImportOfAStoredUploadThatFailsDeletesNothing() async throws {
            let pc = try controller(engine: Self.failingEngine)
            let upload = try storedUpload(for: pc)

            let id = try XCTUnwrap(pc.enqueueFiles([upload.file]).first)
            await pc.queue.awaitProcessing()

            XCTAssertEqual(pc.queue.jobs.first { $0.id == id }?.state, .error, "test premise: the job failed")
            assertIntact(upload, after: "failed")
        }

        func testAPathImportOfAStoredUploadThatIsRemovedDeletesNothing() async throws {
            let pc = try controller(engine: Self.speakingEngine)
            let upload = try storedUpload(for: pc)

            let id = try XCTUnwrap(pc.enqueueFiles([upload.file]).first)
            pc.queue.removeJob(id: id)
            await pc.queue.awaitProcessing()

            XCTAssertFalse(pc.queue.jobs.contains { $0.id == id }, "test premise: the job was removed")
            assertIntact(upload, after: "was removed")
        }
    }
#endif
