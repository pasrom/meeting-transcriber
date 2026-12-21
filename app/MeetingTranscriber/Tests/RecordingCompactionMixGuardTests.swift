@testable import Audio
@testable import MeetingTranscriber
import os
@testable import Pipeline
import XCTest

/// Each check the mix removal makes after its proof, pinned on its own: a
/// change during the proof keeps the mix, and the mark stays or goes as the
/// reason says.
@MainActor
final class RecordingCompactionMixGuardTests: XCTestCase {
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var fixture: RetentionQueueFixture!

    override func setUp() async throws {
        try await super.setUp()
        fixture = try RetentionQueueFixture(tmpDir: makeTempDirectory(prefix: "compaction_mix_guard"))
        fixture.enabled = false
    }

    override func tearDown() async throws {
        fixture = nil
        try await super.tearDown()
    }

    private typealias Summaries = OSAllocatedUnfairLock<[RecordingCompactionSummary]>

    /// Run a compactor with "Keep combined recording" off over the seeded
    /// recording, doing `during` on the main actor right after the proof
    /// passed and before the commit, and return the run's summary.
    private func runWith(
        held: OSAllocatedUnfairLock<Set<String>>? = nil,
        unlinkFails: Bool = false,
        cancelling compactionCancel: Bool = false,
        during: () throws -> Void = {},
    ) async throws -> RecordingCompactionSummary? {
        let excluded: () -> Set<String> = { held?.withLock { $0 } ?? [] }
        let removeMix: (URL) throws -> Void = { url in
            if unlinkFails { throw POSIXError(.EBUSY) }
            try RecordingFileDeleter.unlinkFile(url)
        }
        let gate = StepGate()
        let steps = RecordingCompactionWorker.Steps.live.with(\.proveMix) { app, mic, mix, delay, folder in
            try KeptMixProof.prove(app: app, mic: mic, mix: mix, micDelay: delay, in: folder)
            await gate.pass()
        }
        let summaries = Summaries(initialState: [])
        let report: (RecordingCompactionSummary) -> Void = { summary in summaries.withLock { $0.append(summary) } }
        let compaction = fixture.makeCompaction(
            steps: steps, isEnabled: { false }, dropsMix: { true }, removeMix: removeMix, report: report,
        )
        let output = fixture.output
        let context = RecordingCompaction.Context(
            excludedPaths: excluded, repointJobAudio: { _, _, _ in }, outputRoot: output, scopeRoot: nil, securityScope: .live,
        )
        let run = Task { await compaction.run(context) }
        await waitFor(gate.reached == 1, timeout: .seconds(10))
        try during()
        if compactionCancel { compaction.cancel() }
        gate.open()
        await run.value
        return summaries.withLock { $0 }.last
    }

    // MARK: - What the commit rechecks

    func testATrackChangedDuringTheProofKeepsTheMix() async throws {
        let (jobID, files) = try fixture.seedMixedRecording()
        let summary = try await runWith {
            try AudioMixer.saveWAV(samples: [Float](repeating: 0.2, count: 4000), sampleRate: 16000, url: files.app)
        }
        XCTAssertTrue(CompactionDisk.exists(files.mix), "a mix whose app track changed after its proof was removed")
        XCTAssertEqual(summary?.mixesKept, [.recheckFailed: 1])
        XCTAssertEqual(fixture.savedEntry(of: jobID)?.awaiting, [.mixDrop])
    }

    func testASidecarChangedDuringTheProofKeepsTheMix() async throws {
        let (jobID, files) = try fixture.seedMixedRecording()
        let summary = try await runWith {
            try RecordingSidecar.writeTestRecordingSidecar(besideMix: files.mix, micDelay: 0.5)
        }
        XCTAssertTrue(CompactionDisk.exists(files.mix), "a mix whose sidecar changed after its proof was removed")
        XCTAssertEqual(summary?.mixesKept, [.recheckFailed: 1])
        XCTAssertEqual(fixture.savedEntry(of: jobID)?.awaiting, [.mixDrop])
    }

    func testAJobTakingAFileIntoUseDuringTheProofKeepsTheMix() async throws {
        let (jobID, files) = try fixture.seedMixedRecording()
        let held = OSAllocatedUnfairLock<Set<String>>(initialState: [])
        let summary = try await runWith(held: held) {
            held.withLock { $0 = [RecordingRetentionPolicy.pathKey(files.mic)] }
        }
        XCTAssertTrue(CompactionDisk.exists(files.mix))
        XCTAssertEqual(summary?.mixesKept, [.recheckFailed: 1])
        XCTAssertEqual(fixture.savedEntry(of: jobID)?.awaiting, [.mixDrop])
    }

    /// Retention would delete the recording now: nothing to gain from
    /// removing its mix first, and the pass, not the compactor, decides.
    func testARecordingThatCameDueDuringTheProofKeepsItsMix() async throws {
        let (jobID, files) = try fixture.seedMixedRecording()
        let summary = try await runWith { fixture.enabled = true }
        XCTAssertTrue(CompactionDisk.exists(files.mix), "the compactor removed part of a recording retention owns now")
        XCTAssertEqual(summary?.mixesKept, [.recheckFailed: 1])
        XCTAssertEqual(fixture.savedEntry(of: jobID)?.awaiting, [.mixDrop])
    }

    /// A registry that could not be saved may name a path a newer recording
    /// took over: nothing is removed until it is saved again.
    func testAnUnsavedRegistryKeepsTheMix() async throws {
        let (jobID, files) = try fixture.seedMixedRecording()
        let logDir = fixture.logDir
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: logDir.path) }
        let summary = try await runWith {
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: logDir.path)
            fixture.retention.registry.markOutputExported(jobID: UUID())
            fixture.retention.registry.register(
                jobID: UUID(), paths: [fixture.output.appendingPathComponent("other.wav")], root: fixture.output, recordedAt: Date(),
            )
            XCTAssertFalse(fixture.retention.registry.isPersisted, "test premise: the save failed")
        }
        XCTAssertTrue(CompactionDisk.exists(files.mix), "a mix was removed while the registry was not saved")
        XCTAssertEqual(summary?.mixesKept, [.recheckFailed: 1])
        // The folder stays read-only, so the mark is read from memory.
        XCTAssertEqual(fixture.retention.registry.entry(of: jobID, under: fixture.output)?.awaiting, [.mixDrop])
    }

    /// An unlink that fails leaves the mix listed and the mark for another try.
    func testAFailedUnlinkKeepsTheMixListedAndMarked() async throws {
        let (jobID, files) = try fixture.seedMixedRecording()
        let summary = try await runWith(unlinkFails: true)
        XCTAssertTrue(CompactionDisk.exists(files.mix))
        XCTAssertEqual(fixture.listedNames, Set(files.all.map(\.lastPathComponent)))
        XCTAssertEqual(summary?.mixesKept, [.unlinkFailed: 1])
        XCTAssertEqual(fixture.savedEntry(of: jobID)?.awaiting, [.mixDrop])
    }

    func testACancelDuringTheProofKeepsTheMixAndTheMark() async throws {
        let (jobID, files) = try fixture.seedMixedRecording()
        _ = try await runWith(cancelling: true)
        XCTAssertTrue(CompactionDisk.exists(files.mix))
        XCTAssertEqual(fixture.savedEntry(of: jobID)?.awaiting, [.mixDrop])
    }

    /// A rename of the whole recording while its files are looked at makes
    /// the old paths read as gone. That is no verdict on the recording: the
    /// mark stays, under the new names.
    func testARenameWhileTheFilesAreLookedAtKeepsTheMark() async throws {
        let gate = StepGate()
        let steps = RecordingCompactionWorker.Steps.live.with(\.fileFacts) { url in
            if url.lastPathComponent.hasSuffix(RecordingFileSuffix.mix) { await gate.pass() }
            return RecordingCompaction.liveFacts(of: url)
        }
        let compaction = fixture.makeCompaction(steps: steps, isEnabled: { false }, dropsMix: { true })
        let (jobID, files) = try fixture.seedMixedRecording()
        let run = Task { await compaction.run(fixture.compactionContext()) }
        await waitFor(gate.reached == 1, timeout: .seconds(10))

        let moves = files.all.map { url in
            (url, url.deletingLastPathComponent().appendingPathComponent(
                url.lastPathComponent.replacingOccurrences(of: "20270115_120000", with: "budget_review"),
            ))
        }
        for (from, to) in moves {
            try FileManager.default.moveItem(at: from, to: to)
        }
        fixture.retention.registry.repoint(jobID: jobID, moves: moves)
        gate.open()
        await run.value

        XCTAssertEqual(fixture.savedEntry(of: jobID)?.awaiting, [.mixDrop], "a rename cleared the mark for good")
    }

    // MARK: - Why a proof did not pass

    func testNoRoomForTheRebuildKeepsTheMark() async throws {
        let (jobID, files) = try fixture.seedMixedRecording()
        let summaries = Summaries(initialState: [])
        let steps = RecordingCompactionWorker.Steps.live.with(\.proveMix) { _, _, _, _, _ in
            throw KeptMixProof.Failure.lowSpace
        }
        let compaction = fixture.makeCompaction(
            steps: steps, isEnabled: { false }, dropsMix: { true },
            report: { summary in summaries.withLock { $0.append(summary) } },
        )

        await compaction.run(fixture.compactionContext())

        XCTAssertTrue(CompactionDisk.exists(files.mix))
        XCTAssertEqual(summaries.withLock { $0 }.last?.mixesKept, [.lowSpace: 1])
        XCTAssertEqual(fixture.savedEntry(of: jobID)?.awaiting, [.mixDrop])
    }

    /// A proof that could not write its rebuild (here its folder cannot be
    /// made) is no verdict on the recording: the mark stays.
    func testARebuildThatCannotBeWrittenKeepsTheMark() async throws {
        let (jobID, files) = try fixture.seedMixedRecording()
        try Data("in the way".utf8).write(to: fixture.proofFolder)
        let summaries = Summaries(initialState: [])
        let compaction = fixture.makeCompaction(
            isEnabled: { false }, dropsMix: { true }, report: { summary in summaries.withLock { $0.append(summary) } },
        )

        await compaction.run(fixture.compactionContext())

        XCTAssertTrue(CompactionDisk.exists(files.mix))
        XCTAssertEqual(summaries.withLock { $0 }.last?.mixesKept, [.rebuildFailed: 1])
        XCTAssertEqual(fixture.savedEntry(of: jobID)?.awaiting, [.mixDrop])
    }

    // MARK: - Two listed mixes

    /// Two listed mixes wait only for a FLAC part that will take this entry:
    /// one marked for FLAC while the setting is on, even before the probe
    /// answered. An entry with no FLAC mark gives up at once.
    func testTwoListedMixesWaitOnlyForTheEntrysOwnFLACMark() async throws {
        for (marks, codec, waits) in [
            (Set<CompactionKind>([.mixDrop]), KeptRecordingCodecStatus.available, false),
            ([.mixDrop, .flac], .unknown, true),
        ] {
            let (jobID, files) = try fixture.seedMixedRecording(marks: marks)
            let flacMix = try compressedTrack(files.mix)
            try FileManager.default.copyItem(at: files.mix, to: flacMix)
            fixture.retention.registry.register(jobID: jobID, paths: [flacMix], root: fixture.output, recordedAt: Date())
            let compaction = fixture.makeCompaction(isEnabled: { true }, dropsMix: { true }, codec: codec)

            await compaction.run(fixture.compactionContext())

            XCTAssertTrue(CompactionDisk.exists(files.mix))
            XCTAssertEqual(
                fixture.savedEntry(of: jobID)?.awaiting.contains(.mixDrop), waits, "marks \(marks), codec \(codec)",
            )
            fixture.retention.registry.remove(fixture.retention.registry.entries)
        }
    }

    // MARK: - The proof folder

    /// A rebuild a quit left behind is private full-size audio: every run
    /// removes an old one, also a run that owes no mix.
    func testEveryRunRemovesAnOldRebuild() async throws {
        let folder = fixture.proofFolder
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let old = folder.appendingPathComponent("old.wav")
        try Data([1]).write(to: old)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-3700)], ofItemAtPath: old.path)
        let compaction = fixture.makeCompaction(isEnabled: { false }, dropsMix: { false })

        await compaction.run(fixture.compactionContext())

        XCTAssertFalse(CompactionDisk.exists(old))
    }
}
