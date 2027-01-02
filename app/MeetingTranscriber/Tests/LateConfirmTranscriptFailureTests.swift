@testable import MeetingTranscriber
@testable import Pipeline
@testable import SpeechProcessing
import XCTest

/// A late speaker confirmation whose transcript cannot be used. The job still
/// ends `.done`, like the auto-accept path, so it has to say on the job that no
/// names were applied and no protocol was made. Its own file because
/// `SpeakerNamingSessionTests` is at the `type_body_length` cap.
@MainActor
final class LateConfirmTranscriptFailureTests: XCTestCase {
    /// A confirm whose transcript cannot be read applies no names and makes no
    /// protocol. It still ends `.done`, like the auto-accept path, but it must
    /// say so on the job rather than look like a normal finish.
    func testLateConfirmWithAnUnreadableTranscriptWarnsOnTheJob() async throws {
        let tmp = try makeTempDirectory(prefix: "LateConfirmUnreadable")
        for transcriptPath in [tmp.appendingPathComponent("gone.txt"), nil] {
            let session = NamingSessionFixture.session(outputDir: tmp)
            let mock = NamingSessionMockDelegate()
            session.delegate = mock
            let job = NamingSessionFixture.pendingJob(namingSlug: "standup_abcd1234", transcriptPath: transcriptPath)
            mock.jobs[job.id] = job
            session.speakerNamingDataByJob[job.id] = NamingSessionFixture.namingData(jobID: job.id)

            session.completeSpeakerNaming(
                jobID: job.id, result: .confirmed(["SPEAKER_0": "Speaker A"]), source: .dialog,
            )

            await waitFor(mock.jobs[job.id]?.state == .done, timeout: .seconds(2))
            XCTAssertTrue(mock.generateProtocolCalls.isEmpty)
            XCTAssertEqual(
                mock.warnings.map(\.message), ["Protocol not generated — transcript file is missing"],
                "transcript \(transcriptPath?.lastPathComponent ?? "nil")",
            )
        }
    }

    /// A transcript that reads but cannot be rewritten keeps its old labels and
    /// gets no protocol either, so that finish is flagged as well.
    func testLateConfirmThatCannotRewriteTheTranscriptWarnsOnTheJob() async throws {
        let folder = try makeTempDirectory(prefix: "LateConfirmReadOnly")
        let transcriptPath = folder.appendingPathComponent("transcript.txt")
        try "[00:00] SPEAKER_0: hello".write(to: transcriptPath, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }

        let session = NamingSessionFixture.session(outputDir: folder)
        let mock = NamingSessionMockDelegate()
        session.delegate = mock
        let job = NamingSessionFixture.pendingJob(namingSlug: "standup_abcd1234", transcriptPath: transcriptPath)
        mock.jobs[job.id] = job
        session.speakerNamingDataByJob[job.id] = NamingSessionFixture.namingData(jobID: job.id)

        session.completeSpeakerNaming(
            jobID: job.id, result: .confirmed(["SPEAKER_0": "Speaker A"]), source: .dialog,
        )

        await waitFor(mock.jobs[job.id]?.state == .done, timeout: .seconds(2))
        XCTAssertTrue(mock.generateProtocolCalls.isEmpty)
        XCTAssertEqual(
            mock.warnings.map(\.message),
            ["Protocol not generated: rewriting the transcript with the speaker names failed"],
        )
    }

    /// The names are in no file then. An app that ends before the end of the
    /// job is saved must ask for them again, not make notes of the old labels.
    func testAConfirmThatCouldNotRewriteAsksAgainAfterACrash() async throws {
        for (isSaved, isReadable) in [(false, true), (true, true), (false, false), (true, false)] {
            let fixture = try RetentionQueueFixture(tmpDir: makeTempDirectory(prefix: "LateConfirmCrash"))
            fixture.enabled = false
            let writer: @Sendable ([PipelineJob], URL) throws -> Void = { jobs, url in
                if !isSaved, jobs.contains(where: { $0.state == .done }) { throw CocoaError(.fileWriteOutOfSpace) }
                try PipelineSnapshot.save(jobs, to: url)
            }
            let queue = fixture.makeQueue(parksForNaming: true, snapshotWriter: writer)
            let job = try fixture.makeRecordedJob()
            queue.enqueue(job)
            await queue.awaitProcessing()
            let waiting = try XCTUnwrap(queue.jobs.first)
            XCTAssertEqual(waiting.state, .speakerNamingPending, "test premise")
            // A file is rewritten by way of a new one in its folder.
            let locked = try isReadable ? XCTUnwrap(waiting.transcriptPath).deletingLastPathComponent() : XCTUnwrap(waiting.transcriptPath)
            try FileManager.default.setAttributes([.posixPermissions: isReadable ? 0o500 : 0], ofItemAtPath: locked.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path) }

            queue.completeSpeakerNaming(jobID: job.id, result: .confirmed(["R_SPEAKER_0": "Speaker A"]), source: .dialog)
            for task in queue.naming.lateWork[job.id].map({ Array($0.values) }) ?? [] {
                await task.value
            }
            XCTAssertEqual(queue.jobs.first?.state, .done)
            XCTAssertEqual(SpeakerNamingStore(outputDir: fixture.output).hasNamingData(slug: waiting.namingSlug), !isSaved, "readable: \(isReadable)")
            guard !isSaved else { continue }

            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path)
            // What a crash leaves: the list on disk, not the one still to be written.
            let saved = fixture.logDir.appendingPathComponent(PipelineSnapshot.snapshotFilename)
            fixture.logDir = try makeTempDirectory(prefix: "LateConfirmCrashLog")
            try FileManager.default.copyItem(at: saved, to: fixture.logDir.appendingPathComponent(PipelineSnapshot.snapshotFilename))
            let generator = MockProtocolGen()
            let restored = fixture.makeQueue(protocolGen: generator, parksForNaming: true)
            restored.loadSnapshot()
            restored.triggerProcessing()
            await restored.awaitProcessing()
            XCTAssertEqual(restored.jobs.first?.state, .speakerNamingPending)
            XCTAssertFalse(generator.generateCalled, "notes of a transcript without the names")
        }
    }
}
