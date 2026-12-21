@testable import MeetingTranscriber
import os
@testable import Pipeline
import XCTest

/// Which verdicts of the mix part clear an entry's mark and which keep it:
/// only bad content repeats on every run; what the environment or a change
/// meanwhile caused may not.
@MainActor
final class RecordingCompactionMixVerdictTests: XCTestCase {
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var fixture: RetentionQueueFixture!

    override func setUp() async throws {
        try await super.setUp()
        fixture = try RetentionQueueFixture(tmpDir: makeTempDirectory(prefix: "compaction_mix_verdict"))
        fixture.enabled = false
    }

    override func tearDown() async throws {
        fixture = nil
        try await super.tearDown()
    }

    private typealias Summaries = OSAllocatedUnfairLock<[RecordingCompactionSummary]>

    private func makeCompaction(
        summaries: Summaries, steps: RecordingCompactionWorker.Steps = .live,
    ) -> RecordingCompaction {
        let report: (RecordingCompactionSummary) -> Void = { summary in summaries.withLock { $0.append(summary) } }
        return fixture.makeCompaction(steps: steps, isEnabled: { false }, dropsMix: { true }, report: report)
    }

    /// Move the whole seeded recording to another stem and repoint its entry,
    /// as an AI-title rename does.
    private func rename(_ files: KeptMixPolicy.Files, of jobID: UUID) throws {
        let moves = files.all.map { url in
            (url, url.deletingLastPathComponent().appendingPathComponent(
                url.lastPathComponent.replacingOccurrences(of: "20270115_120000", with: "budget_review"),
            ))
        }
        for (from, to) in moves {
            try FileManager.default.moveItem(at: from, to: to)
        }
        fixture.retention.registry.repoint(jobID: jobID, moves: moves)
    }

    // MARK: - Bad content against the environment

    /// A track that cannot be opened for a reason that is not its content
    /// (here no permission to read it) is no verdict on the recording.
    func testATrackThatCannotBeOpenedForLackOfPermissionKeepsTheMark() async throws {
        let (jobID, files) = try fixture.seedMixedRecording()
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: files.mic.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: files.mic.path) }
        let summaries = Summaries(initialState: [])

        await makeCompaction(summaries: summaries).run(fixture.compactionContext())

        XCTAssertTrue(CompactionDisk.exists(files.mix))
        XCTAssertEqual(summaries.withLock { $0 }.last?.mixesKept, [.rebuildFailed: 1])
        XCTAssertEqual(fixture.savedEntry(of: jobID)?.awaiting, [.mixDrop], "a permission error cleared the mark for good")
    }

    /// A WAV whose header promises a data chunk that is not there: bad
    /// content, which repeats on every run.
    func testATruncatedTrackClearsTheMark() async throws {
        let (jobID, files) = try fixture.seedMixedRecording()
        try Data("RIFF\u{24}\0\0\0WAVEfmt ".utf8).write(to: files.app)
        let summaries = Summaries(initialState: [])

        await makeCompaction(summaries: summaries).run(fixture.compactionContext())

        XCTAssertTrue(CompactionDisk.exists(files.mix))
        XCTAssertEqual(summaries.withLock { $0 }.last?.mixesKept, [.undecodable: 1])
        XCTAssertEqual(fixture.savedEntry(of: jobID)?.awaiting, [])
    }

    /// A mix kept as FLAC whose stream is damaged part way: the compare's
    /// read stops there with `eofErr` (measured on macOS 27 for bytes
    /// flipped in the middle of a FLAC file; a WAV with flipped samples reads
    /// through and is a mismatch). Bad content, which repeats on every run.
    func testAFLACMixDamagedPartWayClearsTheMark() async throws {
        let (jobID, files) = try fixture.seedMixedRecording()
        let flacMix = try compressedTrack(files.mix)
        let partial = KeptRecordingCompressor.partialURL(for: flacMix)
        try KeptRecordingCompressor().prepare(source: files.mix, partial: partial)
        try FileManager.default.moveItem(at: partial, to: flacMix)
        var data = try Data(contentsOf: flacMix)
        for index in data.count / 2 ..< data.count / 2 + 4096 {
            data[index] ^= 0xA5
        }
        try data.write(to: flacMix)
        try FileManager.default.removeItem(at: files.mix)
        fixture.retention.registry.register(jobID: jobID, paths: [flacMix], root: fixture.output, recordedAt: Date())
        fixture.retention.registry.forget([files.mix], of: jobID)
        let summaries = Summaries(initialState: [])

        await makeCompaction(summaries: summaries).run(fixture.compactionContext())

        XCTAssertTrue(CompactionDisk.exists(flacMix))
        XCTAssertEqual(summaries.withLock { $0 }.last?.mixesKept, [.undecodable: 1])
        XCTAssertEqual(fixture.savedEntry(of: jobID)?.awaiting, [])
    }

    /// An empty file in place of a track opens as nothing (the unspecified
    /// `'wht?'`, which a file that vanished meanwhile also gives): a regular
    /// file of no bytes is told apart by its facts and kept for good.
    func testAnEmptyTrackFileClearsTheMark() async throws {
        let (jobID, files) = try fixture.seedMixedRecording()
        try Data().write(to: files.app)
        let summaries = Summaries(initialState: [])

        await makeCompaction(summaries: summaries).run(fixture.compactionContext())

        XCTAssertTrue(CompactionDisk.exists(files.mix))
        XCTAssertEqual(summaries.withLock { $0 }.last?.mixesKept, [.emptyFile: 1])
        XCTAssertEqual(fixture.savedEntry(of: jobID)?.awaiting, [])
    }

    /// The live check refuses a file in a folder this process cannot write.
    func testTheLiveUnlinkCheckRefusesAReadOnlyFolder() throws {
        let folder = fixture.tmpDir.appendingPathComponent("read_only", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("a_mix.wav")
        try Data([1]).write(to: file)
        XCTAssertTrue(RecordingCompaction.liveCanUnlink(file), "test premise")
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }

        XCTAssertFalse(RecordingCompaction.liveCanUnlink(file))
    }

    // MARK: - A mix that cannot be removed

    /// A mix the folder or its flags will not let go (locked in Finder) is not
    /// proven again on every run for nothing: the proof is skipped and the
    /// mark kept.
    func testALockedMixIsNotProvenAndKeepsTheMark() async throws {
        let (jobID, files) = try fixture.seedMixedRecording()
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: files.mix.path)
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: files.mix.path) }
        let proofs = OSAllocatedUnfairLock(initialState: 0)
        let steps = RecordingCompactionWorker.Steps.live.with(\.proveMix) { app, mic, mix, delay, folder in
            proofs.withLock { $0 += 1 }
            try KeptMixProof.prove(app: app, mic: mic, mix: mix, micDelay: delay, in: folder)
        }
        let summaries = Summaries(initialState: [])

        await makeCompaction(summaries: summaries, steps: steps).run(fixture.compactionContext())

        XCTAssertEqual(proofs.withLock { $0 }, 0, "a mix that cannot be removed was proven")
        XCTAssertTrue(CompactionDisk.exists(files.mix))
        XCTAssertEqual(summaries.withLock { $0 }.last?.mixesKept, [.unlinkFailed: 1])
        XCTAssertEqual(fixture.savedEntry(of: jobID)?.awaiting, [.mixDrop])
    }

    // MARK: - The two cancel checks

    /// A cancel during the proof stops the part right after it: the folder
    /// is not even flushed.
    func testACancelDuringTheProofStopsBeforeTheFlush() async throws {
        let gate = StepGate()
        let flushes = OSAllocatedUnfairLock(initialState: 0)
        let steps = RecordingCompactionWorker.Steps.live
            .with(\.proveMix) { app, mic, mix, delay, folder in
                try KeptMixProof.prove(app: app, mic: mic, mix: mix, micDelay: delay, in: folder)
                await gate.pass()
            }
            .with(\.syncFolder) { _ in flushes.withLock { $0 += 1 } }
        let compaction = makeCompaction(summaries: Summaries(initialState: []), steps: steps)
        let (jobID, files) = try fixture.seedMixedRecording()
        let run = Task { await compaction.run(fixture.compactionContext()) }
        await waitFor(gate.reached == 1, timeout: .seconds(10))

        compaction.cancel()
        gate.open()
        await run.value

        XCTAssertEqual(flushes.withLock { $0 }, 0)
        XCTAssertTrue(CompactionDisk.exists(files.mix))
        XCTAssertEqual(fixture.savedEntry(of: jobID)?.awaiting, [.mixDrop])
    }

    /// A cancel during the flush, after the proof's own check, is caught by
    /// the commit turn.
    func testACancelDuringTheFlushKeepsTheMix() async throws {
        let held = DispatchSemaphore(value: 0)
        let flushing = OSAllocatedUnfairLock(initialState: false)
        let steps = RecordingCompactionWorker.Steps.live.with(\.syncFolder) { _ in
            flushing.withLock { $0 = true }
            held.wait()
        }
        let compaction = makeCompaction(summaries: Summaries(initialState: []), steps: steps)
        let (jobID, files) = try fixture.seedMixedRecording()
        let run = Task { await compaction.run(fixture.compactionContext()) }
        await waitFor(flushing.withLock { $0 }, timeout: .seconds(10))

        compaction.cancel()
        held.signal()
        await run.value

        XCTAssertTrue(CompactionDisk.exists(files.mix), "a cancel during the flush did not stop the removal")
        XCTAssertEqual(fixture.savedEntry(of: jobID)?.awaiting, [.mixDrop])
    }

    // MARK: - A verdict on paths that moved

    /// A proof that found a difference after the recording was renamed
    /// under it is no verdict on the recording: the mark stays.
    func testAMismatchAfterARenameDuringTheProofKeepsTheMark() async throws {
        let gate = StepGate()
        let steps = RecordingCompactionWorker.Steps.live.with(\.proveMix) { _, _, _, _, _ in
            await gate.pass()
            throw KeptRecordingCompressor.Failure.mismatch
        }
        let compaction = makeCompaction(summaries: Summaries(initialState: []), steps: steps)
        let (jobID, files) = try fixture.seedMixedRecording()
        let run = Task { await compaction.run(fixture.compactionContext()) }
        await waitFor(gate.reached == 1, timeout: .seconds(10))

        try rename(files, of: jobID)
        gate.open()
        await run.value

        XCTAssertEqual(fixture.savedEntry(of: jobID)?.awaiting, [.mixDrop])
    }

    /// The same for a sidecar that could no longer be read because the
    /// recording was renamed after its file facts were taken.
    func testAnUnreadableSidecarAfterARenameKeepsTheMark() async throws {
        let gate = StepGate()
        let steps = RecordingCompactionWorker.Steps.live.with(\.fileFacts) { url in
            let facts = RecordingCompaction.liveFacts(of: url)
            if RecordingRetentionPolicy.isRecordingSidecar(url) { await gate.pass() }
            return facts
        }
        let compaction = makeCompaction(summaries: Summaries(initialState: []), steps: steps)
        let (jobID, files) = try fixture.seedMixedRecording()
        let run = Task { await compaction.run(fixture.compactionContext()) }
        await waitFor(gate.reached == 1, timeout: .seconds(10))

        try rename(files, of: jobID)
        gate.open()
        await run.value

        XCTAssertEqual(fixture.savedEntry(of: jobID)?.awaiting, [.mixDrop])
    }
}
