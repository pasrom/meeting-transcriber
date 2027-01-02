@testable import Audio
@testable import MeetingTranscriber
@testable import Pipeline
import XCTest

/// The app ends while the files of a job take the title of its notes: some are
/// under the new name, and the saved job has the old one. The next launch
/// finds every file again and makes the notes from the saved transcript.
@MainActor
final class InterruptedTitleRenameTests: XCTestCase {
    // swiftlint:disable:previous balanced_xctest_lifecycle
    // swiftlint:disable implicitly_unwrapped_optional
    private var root: URL!
    private var states: DiskStates!
    // swiftlint:enable implicitly_unwrapped_optional

    override func setUp() async throws {
        try await super.setUp()
        root = try makeTempDirectory(prefix: "interrupted-rename")
        states = try DiskStates(of: root, in: makeTempDirectory(prefix: "interrupted-rename-states"))
    }

    /// The state before and after each move is a place where the app can end.
    private func movingArtifacts(_ from: URL, _ to: URL) throws {
        states.copy()
        try PipelineQueue.liveMoveArtifact(from, to)
        states.copy()
    }

    private func titledGenerator(onGenerate: (() -> Void)? = nil) -> MockProtocolGen {
        let generator = MockProtocolGen()
        generator.headingTitle = "Sprint Planning"
        generator.onGenerate = onGenerate
        return generator
    }

    /// Its retention deletes nothing here, it only lists.
    private func makeFixture() throws -> RetentionQueueFixture {
        let fixture = try RetentionQueueFixture(tmpDir: root)
        fixture.enabled = false
        return fixture
    }

    /// `imported` leaves the audio where the user has it, so only the
    /// transcript and the sidecars of the job are renamed.
    private func runMeeting(
        in fixture: RetentionQueueFixture, imported: Bool = false,
        snapshotWriter: @escaping @Sendable ([PipelineJob], URL) throws -> Void,
    ) async throws -> PipelineQueue {
        let (queue, job) = try makeMeeting(in: fixture, imported: imported, snapshotWriter: snapshotWriter)
        queue.enqueue(job)
        await queue.awaitProcessing()
        await queue.awaitSnapshotFlush()
        return queue
    }

    private func makeMeeting(
        in fixture: RetentionQueueFixture, imported: Bool = false,
        snapshotWriter: @escaping @Sendable ([PipelineJob], URL) throws -> Void,
    ) throws -> (PipelineQueue, PipelineJob) {
        let imports = root.appendingPathComponent("imports")
        try FileManager.default.createDirectory(at: imports, withIntermediateDirectories: true)
        var job = try fixture.makeRecordedJob(in: imported ? imports : nil, pcm16: true)
        job.useAITitleForFilenames = true
        if !imported { try RecordingSidecar.writeTestRecordingSidecar(besideMix: XCTUnwrap(job.mixPath)) }
        let queue = fixture.makeQueue(
            protocolGen: titledGenerator { [states] in states?.start() },
            moveArtifact: movingArtifacts, snapshotWriter: snapshotWriter,
        )
        return (queue, job)
    }

    func testEveryPointOfTheRenameEndsWithAllFilesAndTheNotes() async throws {
        for imported in [false, true] {
            states = try DiskStates(of: root, in: makeTempDirectory(prefix: "interrupted-rename-\(imported)"))
            let queue = try await runMeeting(in: makeFixture(), imported: imported, snapshotWriter: savingNewNamesAfterTheTurn())
            let finished = try XCTUnwrap(queue.jobs.first)
            XCTAssertEqual(finished.namingSlug, "sprint_planning", "test premise: the files were renamed")
            let contents = try contents(of: finished)
            queue.retire()

            var halfway = 0
            for (index, state) in states.all.enumerated() {
                let place = "state \(index), imported \(imported)"
                try states.restore(state)
                let fixture = try makeFixture()
                let saved = try XCTUnwrap(PipelineSnapshot.load(from: fixture.logDir)?.first, place)
                guard saved.state == .generatingProtocol else { continue }
                if try !fixture.exists(XCTUnwrap(saved.transcriptPath)) { halfway += 1 }
                var tracksNamed: String?
                var listed: [String] = []
                var calls = 0
                let relaunched = fixture.makeQueue(protocolGen: titledGenerator {
                    calls += 1
                    listed = fixture.retention.registry.entries.flatMap(\.paths).map(\.lastPathComponent)
                    let sidecar = (saved.namingSlug ?? "") + RecordingSidecar.recordingFilenameSuffix
                    tracksNamed = RecordingSidecar.read(from: fixture.recordingsDir.appendingPathComponent(sidecar))?.files.mix
                })

                relaunched.loadSnapshot()
                await relaunched.awaitProcessing()

                let job = try XCTUnwrap(relaunched.jobs.first, "\(place): the meeting is gone")
                XCTAssertEqual(job.state, .done, place)
                XCTAssertNil(job.unfinishedRename, place)
                XCTAssertEqual((relaunched.engine as? MockEngine)?.transcribeCallCount, 0, "\(place): run again from the audio")
                XCTAssertEqual(calls, saved.protocolPath == nil ? 1 : 0, place)
                XCTAssertEqual(try self.contents(of: job), contents, place)
                let notes = try FileManager.default.contentsOfDirectory(atPath: fixture.protocolsDir.path).filter { $0.hasSuffix(".md") }
                XCTAssertEqual(notes, [job.protocolPath?.lastPathComponent], place)
                if !imported, calls > 0 {
                    XCTAssertEqual(tracksNamed, saved.mixPath?.lastPathComponent, "\(place): before the next rename")
                    XCTAssertTrue(try listed.contains(XCTUnwrap(saved.mixPath).lastPathComponent), "\(place): \(listed)")
                    try assertOneRecording(of: job, in: fixture, place)
                }
                await relaunched.awaitSnapshotFlush()
                relaunched.retire()
            }
            XCTAssertGreaterThan(halfway, 1, "test premise: states with the transcript under the new name")
            try states.restore(states.all[0])
        }
    }

    /// Saves the new names once the turn that set them is over, so that notes
    /// written without waiting for them are on disk by then.
    private func savingNewNamesAfterTheTurn() -> @Sendable ([PipelineJob], URL) throws -> Void {
        { [states] jobs, url in
            if jobs.contains(where: { $0.namingSlug == "sprint_planning" && $0.protocolPath == nil }) { DispatchQueue.main.sync {} }
            try states?.write(jobs, to: url)
        }
    }

    private func contents(of job: PipelineJob) throws -> [Data] {
        try [job.mixPath, job.appPath, job.micPath, job.transcriptPath, job.protocolPath].map { try Data(contentsOf: XCTUnwrap($0)) }
    }

    /// A save that takes longer than the rename waits still lands, with moves
    /// nobody made.
    func testASaveThatLandsLateLeavesTheFilesAlone() async throws {
        let held = DispatchSemaphore(value: 0)
        addTeardownBlock { held.signal() }
        let (queue, meeting) = try makeMeeting(in: makeFixture()) { [states] jobs, url in
            if jobs.contains(where: { $0.unfinishedRename != nil }) { held.wait() }
            try states?.write(jobs, to: url)
        }
        queue.enqueue(meeting)
        await queue.awaitProcessing()
        XCTAssertEqual(queue.jobs.first?.state, .done, "test premise: it went on without the save")
        held.signal()
        await queue.awaitSnapshotFlush()
        try assertNamesKept(by: queue)
        let contents = try contents(of: XCTUnwrap(queue.jobs.first))
        queue.retire()
        let fixture = try makeFixture()
        try restoreLastState { $0.unfinishedRename != nil }
        let relaunched = fixture.makeQueue(protocolGen: titledGenerator())

        relaunched.loadSnapshot()

        XCTAssertNil(relaunched.jobs.first?.unfinishedRename)
        await relaunched.awaitProcessing()
        let job = try XCTUnwrap(relaunched.jobs.first)
        XCTAssertEqual(job.state, .done)
        XCTAssertEqual(try self.contents(of: job), contents)
    }

    @discardableResult
    private func restoreLastState(where matches: (PipelineJob) -> Bool) throws -> PipelineJob {
        for state in states.all.reversed() {
            try states.restore(state)
            if let job = try PipelineSnapshot.load(from: root.appendingPathComponent("logs"))?.first, matches(job) { return job }
        }
        return try XCTUnwrap(nil, "test premise: such a state")
    }

    /// All files are moved, the saved job has the old names.
    private func restoreAllMoved() async throws -> [ArtifactRenamePlan.Move] {
        let queue = try await runMeeting(in: makeFixture(), snapshotWriter: states.write)
        queue.retire()
        let job = try restoreLastState { $0.unfinishedRename != nil }
        let moves = try XCTUnwrap(job.unfinishedRename)
        XCTAssertTrue(moves.allSatisfy { FileManager.default.fileExists(atPath: $0.to.path) }, "test premise")
        return moves
    }

    /// Somebody put other files at two of the old names meanwhile: neither
    /// those nor the meeting's own are touched, and retention keeps its own.
    func testAFileAtAnOldNameIsNotReplaced() async throws {
        let moves = try await restoreAllMoved()
        let suffixes = [RecordingFileSuffix.mix, RecordingSidecar.recordingFilenameSuffix]
        let taken = moves.filter { move in suffixes.contains { move.from.lastPathComponent.hasSuffix($0) } }
        XCTAssertEqual(taken.count, 2, "test premise")
        for move in taken {
            // The sidecar names other files than its own name says.
            try FileManager.default.copyItem(at: move.to, to: move.from)
        }
        let mix = try XCTUnwrap(taken.first { $0.from.pathExtension == "wav" })
        try Data("other".utf8).write(to: mix.from)
        let before = try taken.flatMap { try [Data(contentsOf: $0.from), Data(contentsOf: $0.to)] }
        let fixture = try makeFixture()
        let relaunched = fixture.makeQueue(protocolGen: titledGenerator())

        relaunched.loadSnapshot()

        XCTAssertEqual(try taken.flatMap { try [Data(contentsOf: $0.from), Data(contentsOf: $0.to)] }, before)
        let listed = fixture.retention.registry.entries.flatMap(\.paths).map(\.lastPathComponent)
        XCTAssertTrue(listed.contains(mix.to.lastPathComponent), "\(listed)")
        XCTAssertFalse(listed.contains(mix.from.lastPathComponent), "\(listed)")
        await relaunched.awaitProcessing()
    }

    /// The launch that took the files back ends before that is saved.
    func testASecondLaunchFindsTheFilesTakenBack() async throws {
        _ = try await restoreAllMoved()
        let list = root.appendingPathComponent("logs/pipeline_queue.json")
        let saved = try Data(contentsOf: list)
        let fixture = try makeFixture()
        let first = fixture.makeQueue(protocolGen: nil) { _, _ in }
        first.loadSnapshot()
        first.retire()
        await first.awaitProcessing()
        await first.awaitSnapshotFlush()
        try saved.write(to: list)
        let second = try makeFixture()
        let relaunched = second.makeQueue(protocolGen: titledGenerator())

        relaunched.loadSnapshot()
        await relaunched.awaitProcessing()

        let job = try XCTUnwrap(relaunched.jobs.first)
        XCTAssertEqual(job.state, .done)
        XCTAssertEqual((relaunched.engine as? MockEngine)?.transcribeCallCount, 0)
        try assertOneRecording(of: job, in: second, "second launch")
    }

    /// A replaced queue saves nothing, so it must not move files either.
    func testAQueueReplacedMeanwhileRenamesNothing() async throws {
        let fixture = try makeFixture()
        let retire = ActFromWriter()
        let (queue, job) = try makeMeeting(in: fixture) { jobs, url in
            try PipelineSnapshot.save(jobs, to: url)
            if jobs.contains(where: { $0.unfinishedRename != nil }) { retire.now() }
        }
        retire.onMain = { queue.retire() }
        queue.enqueue(job)
        await queue.awaitProcessing()

        XCTAssertTrue(queue.isRetired, "test premise")
        for folder in [fixture.protocolsDir, fixture.recordingsDir] {
            let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            XCTAssertEqual(names.filter { $0.hasPrefix("sprint_planning") }, [])
        }
    }

    /// Every file in the recordings folder carries the job's name, the sidecar
    /// names the tracks by it, and retention lists them.
    private func assertOneRecording(of job: PipelineJob, in fixture: RetentionQueueFixture, _ place: String) throws {
        let stem = try XCTUnwrap(job.namingSlug)
        let all = try FileManager.default.contentsOfDirectory(atPath: fixture.recordingsDir.path)
        XCTAssertEqual(all.filter { !$0.hasPrefix(stem + "_") }, [], place)
        let suffixes = RecordingFileSuffix.all + [RecordingSidecar.recordingFilenameSuffix]
        let names = all.filter { name in suffixes.contains { name.hasSuffix($0) } }
        XCTAssertEqual(Set(names), Set(suffixes.map { stem + $0 }), place)
        let sidecar = RecordingSidecar.read(from: fixture.recordingsDir.appendingPathComponent(stem + RecordingSidecar.recordingFilenameSuffix))
        XCTAssertEqual(sidecar?.files.mix, job.mixPath?.lastPathComponent, place)
        XCTAssertEqual(Set(fixture.retention.registry.entries.flatMap(\.paths).map(\.lastPathComponent)), Set(names), place)
    }

    /// What is not on disk cannot be taken back, so nothing is renamed then.
    func testWithoutASavedPlanTheFilesKeepTheirNames() async throws {
        struct DiskFull: Error {}
        let queue = try await runMeeting(in: makeFixture()) { jobs, url in
            guard jobs.allSatisfy({ $0.unfinishedRename == nil }) else { throw DiskFull() }
            try PipelineSnapshot.save(jobs, to: url)
        }

        try assertNamesKept(by: queue)
    }

    /// Another meeting can take the title while the plan is being saved.
    func testATitleTakenMeanwhileIsLeftToItsMeeting() async throws {
        let fixture = try makeFixture()
        let other = fixture.protocolsDir.appendingPathComponent("sprint_planning.md")
        let queue = try await runMeeting(in: fixture) { jobs, url in
            if jobs.contains(where: { $0.unfinishedRename != nil }) { try Data("other".utf8).write(to: other) }
            try PipelineSnapshot.save(jobs, to: url)
        }

        try assertNamesKept(by: queue)
        XCTAssertEqual(try String(contentsOf: other, encoding: .utf8), "other")
    }

    /// Cancelled while the plan is being saved, it leaves no notes and no
    /// renamed file.
    func testAJobCancelledMeanwhileIsNotRenamed() async throws {
        let fixture = try makeFixture()
        let cancel = ActFromWriter()
        let (queue, job) = try makeMeeting(in: fixture) { jobs, url in
            if jobs.contains(where: { $0.unfinishedRename != nil }) { cancel.now() }
            try PipelineSnapshot.save(jobs, to: url)
        }
        cancel.onMain = { queue.cancelJob(id: job.id) }
        queue.enqueue(job)
        await queue.awaitProcessing()
        await queue.awaitSnapshotFlush()

        XCTAssertEqual(queue.jobs.map(\.id), [], "test premise: cancelled")
        for folder in [fixture.protocolsDir, fixture.recordingsDir] {
            let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            XCTAssertEqual(names.filter { $0.hasPrefix("sprint_planning") || $0.hasSuffix(".md") }, [])
        }
    }

    /// Runs its action on the main actor from the thread that writes the job list.
    private final class ActFromWriter: @unchecked Sendable {
        var onMain: (@MainActor () -> Void)?

        func now() {
            DispatchQueue.main.sync { MainActor.assumeIsolated { onMain?() } }
        }
    }

    private func assertNamesKept(by queue: PipelineQueue) throws {
        let job = try XCTUnwrap(queue.jobs.first)
        XCTAssertEqual(job.state, .done)
        XCTAssertTrue(try XCTUnwrap(job.namingSlug).hasSuffix(job.shortID))
        XCTAssertNil(job.unfinishedRename)
        XCTAssertTrue(job.warnings.contains { $0.contains("the original names were kept") }, "\(job.warnings)")
        for path in [job.mixPath, job.transcriptPath, job.protocolPath] {
            XCTAssertTrue(try FileManager.default.fileExists(atPath: XCTUnwrap(path).path))
        }
    }

    // MARK: - With voices left out

    private func meetingWithoutTheRadio() async throws -> LeaveVoiceOutFixture {
        let meeting = try LeaveVoiceOutFixture(root: root)
        meeting.usesAITitle = true
        meeting.generator.headingTitle = "Sprint Planning"
        meeting.generator.onGenerate = { [states] in states?.start() }
        let queue = meeting.makeQueue(snapshotWriter: states.write, moveArtifact: movingArtifacts)
        let job = try await meeting.waitingJob(in: queue)
        try queue.completeSpeakerNaming(
            jobID: job.id, result: meeting.answer(leavingOut: [LeaveVoiceOutFixture.radio], of: job, in: queue),
        )
        await waitFor(queue.jobs.first?.state == .done)
        XCTAssertEqual(queue.jobs.first?.namingSlug, "sprint_planning", "test premise: the files were renamed")
        await queue.awaitSnapshotFlush()
        queue.retire()
        meeting.generator.onGenerate = nil
        return meeting
    }

    /// The first state whose saved job has lost sight of its transcript.
    private func restoreHalfwayState(of meeting: LeaveVoiceOutFixture) throws -> PipelineJob {
        var lost: PipelineJob?
        for state in states.all where lost == nil {
            try states.restore(state)
            let job = try XCTUnwrap(PipelineSnapshot.load(from: meeting.log)?.first)
            if try !FileManager.default.fileExists(atPath: XCTUnwrap(job.transcriptPath).path) { lost = job }
        }
        return try XCTUnwrap(lost, "test premise: the transcript is among the renamed files")
    }

    func testAMeetingWithVoicesLeftOutGetsItsNotes() async throws {
        let meeting = try await meetingWithoutTheRadio()
        _ = try restoreHalfwayState(of: meeting)
        let relaunched = meeting.makeQueue()

        relaunched.loadSnapshot()
        await relaunched.awaitProcessing()

        XCTAssertEqual(relaunched.jobs.first?.state, .done, relaunched.jobs.first?.error ?? "")
        XCTAssertEqual(meeting.diarization.runCount, 1, "made again from the recording")
        XCTAssertEqual(meeting.filesWithRadio(), [])
    }

    /// The drive with the files is away at the launch, so nothing can be taken
    /// back before the user has it connected and retries.
    func testRetryFindsTheFilesOnceTheirDriveIsBack() async throws {
        let meeting = try await meetingWithoutTheRadio()
        let job = try restoreHalfwayState(of: meeting)
        let away = root.appendingPathComponent("away")
        try FileManager.default.moveItem(at: meeting.output, to: away)
        let relaunched = meeting.makeQueue()
        relaunched.loadSnapshot()
        await relaunched.awaitProcessing()
        XCTAssertEqual(relaunched.jobs.first?.error, LeaveOutFailure.finishedTranscriptUnreadable.rawValue, "test premise")

        try? FileManager.default.removeItem(at: meeting.output)
        try FileManager.default.moveItem(at: away, to: meeting.output)
        XCTAssertTrue(relaunched.retryJob(id: job.id))
        await relaunched.awaitProcessing()

        XCTAssertEqual(relaunched.jobs.first?.state, .done, relaunched.jobs.first?.error ?? "")
        XCTAssertEqual(meeting.diarization.runCount, 1, "made again from the recording")
        XCTAssertEqual(meeting.filesWithRadio(), [])
    }
}
