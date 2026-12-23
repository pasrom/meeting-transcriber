@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline
import XCTest

/// Of which files of a finished job the app lets a copy go to somebody who may
/// read less than the app: those it made itself or the user picked. The list of
/// jobs is saved in an ordinary file, so a path from it is not enough.
@MainActor
final class NotesCopySourceTests: XCTestCase {
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var fixture: RetentionQueueFixture!
    private var reports: [FinishedNotes] = []

    override func setUp() async throws {
        try await super.setUp()
        fixture = try RetentionQueueFixture(tmpDir: makeTempDirectory(prefix: "notes_copy_source"))
        fixture.enabled = false
    }

    override func tearDown() async throws {
        fixture = nil
        try await super.tearDown()
    }

    // MARK: - Files of this run

    /// A path an API client names is not a file the user picked, and notes made
    /// from it can quote it.
    func testOnlyAPickedTranscriptAndItsNotesMayBeCopied() async throws {
        for picked in [true, false] {
            let queue = makeQueue()
            let transcript = try writeTranscript("chosen-\(picked)")
            queue.enqueueNotes(fromTranscripts: [transcript], pickedByUser: picked)
            await queue.awaitProcessing()

            let report = try XCTUnwrap(reports.last)
            XCTAssertEqual(report.transcriptPath, transcript)
            XCTAssertEqual(report.transcriptSource, picked ? transcript.withoutLinks : nil)
            XCTAssertEqual(report.notesSource, picked ? report.notesPath.withoutLinks : nil)
        }
    }

    /// Without a look at its name: the output folder can change before the
    /// notes are made.
    func testTheQueueKnowsTheFilesItWrote() async throws {
        let queue = makeQueue()
        try queue.enqueue(fixture.makeRecordedJob())
        await queue.awaitProcessing()

        let job = try XCTUnwrap(queue.jobs.first)
        let files = [job.transcriptPath, job.protocolPath].compactMap(\.self)
        XCTAssertEqual(files.count, 2, "test premise")
        for file in files { XCTAssertEqual(queue.knownFiles[job.id]?[file.path], file.withoutLinks) }
    }

    /// The queue is replaced at a watch start; what this run knows stays.
    func testAPickedTranscriptStaysOneInTheNextQueue() async throws {
        let generator = MockProtocolGen()
        generator.shouldThrow = true
        let first = makeQueue(protocolGen: generator)
        let transcript = try writeTranscript("picked")
        let job = try XCTUnwrap(first.enqueueNotes(fromTranscripts: [transcript], pickedByUser: true).queued.first)
        await first.awaitProcessing()

        let second = makeQueue()
        second.adoptJobs(of: first)
        XCTAssertTrue(second.retryMeetingNotes(id: job))
        await second.awaitProcessing()

        XCTAssertEqual(reports.map(\.transcriptSource), [transcript.withoutLinks])
        XCTAssertNotNil(reports.first?.notesSource)
    }

    /// A link in the place of a file this run wrote or moved must not make the
    /// file it leads to one of the app's.
    func testALinkInThePlaceOfAKnownFileIsNotResolved() async throws {
        let foreign = try writeTranscript("foreign")
        func replace(_ url: URL) throws {
            try FileManager.default.removeItem(at: url)
            try FileManager.default.createSymbolicLink(at: url, withDestinationURL: foreign)
        }
        let queue = makeQueue()
        let folder = try XCTUnwrap(PipelineQueue.folderForKnownFile(in: fixture.protocolsDir))
        let job = try ownFiles()
        let notes = try XCTUnwrap(job.protocolPath)
        try replace(notes)
        queue.noteKnownFile(notes, in: folder, of: job.id)
        XCTAssertEqual(queue.copySource(of: notes, for: job), folder.appendingPathComponent(notes.lastPathComponent))

        // The real run, whose files are replaced right after they were renamed.
        let generator = MockProtocolGen()
        generator.headingTitle = "Quarterly Budget"
        let renaming = makeQueue(protocolGen: generator) { from, to in
            try PipelineQueue.liveMoveArtifact(from, to)
            if to.pathExtension == "txt" { try replace(to) }
        }
        var renamed = try fixture.makeRecordedJob()
        renamed.useAITitleForFilenames = true
        renamed.saveRawTranscriptSeparately = true
        renaming.enqueue(renamed)
        await renaming.awaitProcessing()

        let report = try XCTUnwrap(reports.last)
        XCTAssertEqual(report.transcriptPath?.lastPathComponent, "quarterly_budget.txt", "test premise")
        XCTAssertEqual(report.transcriptSource, folder.appendingPathComponent("quarterly_budget.txt"))
    }

    /// What it leads to can change until the copy is made.
    func testAPickedLinkIsNotCopied() async throws {
        let queue = makeQueue()
        let link = fixture.output.appendingPathComponent("link.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: writeTranscript("foreign"))
        queue.enqueueNotes(fromTranscripts: [link], pickedByUser: true)
        await queue.awaitProcessing()

        let report = try XCTUnwrap(reports.last)
        XCTAssertEqual(report.transcriptPath, link)
        XCTAssertNil(report.transcriptSource)
        XCTAssertNil(report.notesSource)
    }

    // MARK: - After a restart

    /// The files the app wrote for this job, by their place
    /// and their name.
    func testARestoredJobsOwnFilesMayBeCopied() async throws {
        try await restore(ownFiles())

        let report = try XCTUnwrap(reports.first)
        XCTAssertEqual(report.notesSource, report.notesPath.withoutLinks)
        XCTAssertEqual(report.transcriptSource, report.transcriptPath?.withoutLinks)
        XCTAssertNotNil(report.transcriptSource)
    }

    /// The list of jobs is an ordinary file. A path in it that is no file of
    /// this job is reported, and not copied.
    func testAPathFromTheListIsNotCopied() async throws {
        let elsewhere = fixture.output.appendingPathComponent("elsewhere")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        let files = FileManager.default
        let changes: [(String, (inout PipelineJob, String) throws -> Void)] = [
            ("another folder", { job, stem in
                let other = elsewhere.appendingPathComponent("\(stem).md")
                try files.moveItem(at: XCTUnwrap(job.protocolPath), to: other)
                job.protocolPath = other
            }),
            ("a way out of the folder", { job, stem in
                try files.moveItem(at: XCTUnwrap(job.protocolPath), to: elsewhere.appendingPathComponent("\(stem).md"))
                job.protocolPath = self.fixture.protocolsDir.appendingPathComponent("../elsewhere/\(stem).md")
            }),
            ("another name", { job, _ in
                let other = self.fixture.protocolsDir.appendingPathComponent("20260115_1100_other_0b0e3c1e.md")
                try files.moveItem(at: XCTUnwrap(job.protocolPath), to: other)
                job.protocolPath = other
            }),
            ("another kind", { job, _ in
                let other = try XCTUnwrap(job.protocolPath).deletingPathExtension().appendingPathExtension("json")
                try files.moveItem(at: XCTUnwrap(job.protocolPath), to: other)
                job.protocolPath = other
            }),
            ("a link", { job, _ in
                let path = try XCTUnwrap(job.protocolPath)
                let other = elsewhere.appendingPathComponent("linked")
                try files.moveItem(at: path, to: other)
                try files.createSymbolicLink(at: path, withDestinationURL: other)
            }),
            ("a second name of a file", { job, _ in
                try files.linkItem(at: XCTUnwrap(job.protocolPath), to: elsewhere.appendingPathComponent("second"))
            }),
        ]
        for (name, change) in changes {
            reports = []
            var job = try ownFiles()
            try change(&job, XCTUnwrap(job.namingSlug))
            await restore(job)

            XCTAssertEqual(reports.map(\.notesPath), [job.protocolPath], name)
            XCTAssertNil(reports.first?.notesSource, name)
            XCTAssertNotNil(reports.first?.transcriptSource, name)
        }
    }

    /// Notes made after a restart from a transcript that is no file of the job
    /// were written by this run, but can quote it.
    func testNotesFromAForeignTranscriptAreNotCopied() async throws {
        for foreign in [true, false] {
            reports = []
            var job = try ownFiles()
            try FileManager.default.removeItem(at: XCTUnwrap(job.protocolPath))
            if foreign { job.transcriptPath = try writeTranscript("foreign") }
            await restore(job)

            XCTAssertEqual(reports.map(\.jobID), [job.id])
            XCTAssertEqual(reports.first?.transcriptSource == nil, foreign)
            XCTAssertEqual(reports.first?.notesSource == nil, foreign)
        }
    }

    /// The new name has no job ID in it, and the app gave it to its own files.
    func testFilesRenamedAfterARestartMayBeCopied() async throws {
        var job = try ownFiles()
        try FileManager.default.removeItem(at: XCTUnwrap(job.protocolPath))
        job.useAITitleForFilenames = true
        let generator = MockProtocolGen()
        generator.headingTitle = "Quarterly Budget"
        await restore(job, protocolGen: generator)

        let report = try XCTUnwrap(reports.first)
        XCTAssertEqual(report.transcriptPath?.lastPathComponent, "quarterly_budget.txt", "test premise")
        XCTAssertEqual(report.transcriptSource, report.transcriptPath?.withoutLinks)
        XCTAssertEqual(report.notesSource, report.notesPath.withoutLinks)
    }
}

private extension NotesCopySourceTests {
    func makeQueue(
        protocolGen: MockProtocolGen = MockProtocolGen(),
        moveArtifact: @escaping (URL, URL) throws -> Void = PipelineQueue.liveMoveArtifact,
    ) -> PipelineQueue {
        let queue = fixture.makeQueue(protocolGen: protocolGen, moveArtifact: moveArtifact)
        queue.onNotesFinished = { [weak self] notes in
            self?.reports.append(notes)
            return true
        }
        return queue
    }

    func writeTranscript(_ stem: String) throws -> URL {
        let url = fixture.output.appendingPathComponent("\(stem).txt")
        try "[Me] Hello".write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    /// A job in its notes step, with its transcript and notes where the app
    /// writes them and named as it does.
    func ownFiles() throws -> PipelineJob {
        var job = try fixture.makeRecordedJob()
        job.state = .generatingProtocol
        job.saveRawTranscriptSeparately = true
        let folder = fixture.protocolsDir
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let stem = job.artifactStem
        job.namingSlug = stem
        let (transcript, notes) = (folder.appendingPathComponent("\(stem).txt"), folder.appendingPathComponent("\(stem).md"))
        try "[Me] Hello".write(to: transcript, atomically: true, encoding: .utf8)
        try "# Notes".write(to: notes, atomically: true, encoding: .utf8)
        job.transcriptPath = transcript
        job.protocolPath = notes
        return job
    }

    /// Killed in the notes step, and the app started again.
    func restore(_ job: PipelineJob, protocolGen: MockProtocolGen = MockProtocolGen()) async {
        let killed = makeQueue()
        killed.insertJobForTesting(job)
        killed.saveSnapshot()
        await killed.awaitSnapshotFlush()
        let queue = makeQueue(protocolGen: protocolGen)
        queue.loadSnapshot()
        queue.triggerProcessing()
        await queue.awaitProcessing()
        await queue.awaitSnapshotFlush()
    }
}
