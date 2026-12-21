@testable import MeetingTranscriber
import os
@testable import Pipeline
import XCTest

/// An import of an app and a mic track with no mix beside them has its mix
/// built while it is diarized. That loads both tracks whole, so it must not
/// hold the main actor: re-importing the two tracks is also the way back to a
/// recording whose combined file was removed.
@MainActor
final class ImportMixOffMainActorTests: XCTestCase {
    func testTheImportMixRunsOffTheMainActor() async throws {
        let fixture = try RetentionQueueFixture(tmpDir: makeTempDirectory(prefix: "import_mix"))
        struct Call {
            let onMain: Bool
            let delay: TimeInterval
        }
        let calls = OSAllocatedUnfairLock<[Call]>(initialState: [])
        let mixTracks: PipelineQueue.MixTracks = { app, mic, output, delay in
            calls.withLock { $0.append(Call(onMain: Thread.isMainThread, delay: delay)) }
            try PipelineQueue.liveMixTracks(app, mic, output, delay)
        }
        let queue = fixture.makeQueue(mixTracks: mixTracks)
        let imported = fixture.tmpDir.appendingPathComponent("imported", isDirectory: true)
        try FileManager.default.createDirectory(at: imported, withIntermediateDirectories: true)
        let recorded = try fixture.makeRecordedJob(in: imported, pcm16: true)
        let job = try PipelineJob(
            meetingTitle: "Weekly Sync", appName: "File", mixPath: nil,
            appPath: XCTUnwrap(recorded.appPath), micPath: XCTUnwrap(recorded.micPath), micDelay: 0.25,
        )

        queue.enqueue(job)
        await queue.processNext()

        XCTAssertEqual(queue.jobs.first?.state, .done)
        let made = calls.withLock { $0 }
        XCTAssertEqual(made.map(\.onMain), [false], "the mix is built once, off the main thread")
        XCTAssertEqual(made.map(\.delay), [0.25], "with the job's mic delay")
    }
}
