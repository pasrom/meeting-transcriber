@testable import Audio
@testable import MeetingTranscriber
import os
@testable import Pipeline
import XCTest

/// "Keep combined recording" off: after a two-track job is done, the
/// compactor removes its mix once a rebuild from the two tracks and the
/// sidecar's delay matched it, and keeps it in every other case.
@MainActor
final class RecordingCompactionMixTests: XCTestCase {
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var fixture: RetentionQueueFixture!

    override func setUp() async throws {
        try await super.setUp()
        fixture = try RetentionQueueFixture(tmpDir: makeTempDirectory(prefix: "compaction_mix"))
        // Off, so the recording stays for the compactor.
        fixture.enabled = false
    }

    override func tearDown() async throws {
        fixture = nil
        try await super.tearDown()
    }

    private var recordings: URL {
        fixture.recordingsDir
    }

    private func names(_ urls: [URL]) -> Set<String> {
        Set(urls.map(\.lastPathComponent))
    }

    /// A compactor with "Keep combined recording" off and FLAC off, keeping
    /// each run's summary.
    private func makeDroppingCompaction(
        steps: RecordingCompactionWorker.Steps = .live,
        dropsMix: @escaping () -> Bool = { true },
        flac: Bool = false,
        removeMix: @escaping (URL) throws -> Void = RecordingFileDeleter.unlinkFile,
        summaries: OSAllocatedUnfairLock<[RecordingCompactionSummary]>? = nil,
    ) -> RecordingCompaction {
        let report: (RecordingCompactionSummary) -> Void = { summary in summaries?.withLock { $0.append(summary) } }
        return fixture.makeCompaction(
            steps: steps, isEnabled: { flac }, dropsMix: dropsMix, removeMix: removeMix, report: report,
        )
    }

    // MARK: - The wiring

    /// Off, a finished two-track recording keeps its app track, mic track
    /// and sidecar, all listed; the mix is gone and unlisted; the sidecar
    /// still names it; the mark is cleared. The delay is not zero, so a
    /// proof that ignored the sidecar would keep the mix.
    func testOffADualRecordingKeepsTwoTracksAndTheSidecar() async throws {
        let compaction = makeDroppingCompaction()
        let queue = fixture.makeQueue(compaction: compaction)
        let (job, files) = try await fixture.finishMixedRecording(in: queue, delay: 0.3)

        await waitForCompactionIdle(compaction)

        XCTAssertFalse(CompactionDisk.exists(files.mix), "the mix is still there")
        XCTAssertTrue([files.app, files.mic, files.sidecar].allSatisfy(CompactionDisk.exists))
        XCTAssertEqual(fixture.listedNames, names([files.app, files.mic, files.sidecar]))
        XCTAssertEqual(fixture.savedEntry(of: job.id)?.awaiting, [], "the mark stayed")
        let sidecar = try XCTUnwrap(RecordingSidecar.read(from: files.sidecar))
        XCTAssertEqual(sidecar.files.mix, files.mix.lastPathComponent, "the sidecar keeps naming the mix")
        XCTAssertEqual(sidecar.micDelaySeconds, 0.3)
        XCTAssertEqual(fixture.unlistedRecordingFiles(), [])
    }

    /// The default: the mix stays and nothing is marked for it.
    func testOnKeepsTheMix() async throws {
        let compaction = makeDroppingCompaction(dropsMix: { false }, flac: true)
        let queue = fixture.makeQueue(compaction: compaction)
        let (job, files) = try await fixture.finishMixedRecording(in: queue)

        await waitForCompactionIdle(compaction)

        let flacMix = try compressedTrack(files.mix)
        XCTAssertTrue(CompactionDisk.exists(flacMix), "the mix is kept, as FLAC")
        XCTAssertFalse(fixture.savedEntry(of: job.id)?.awaiting.contains(.mixDrop) ?? true)
    }

    /// A finished job still in the queue stops naming the mix it lost, and
    /// keeps naming its tracks.
    func testAFinishedJobCarriesNoMixPathAfterwards() async throws {
        let compaction = makeDroppingCompaction()
        let queue = fixture.makeQueue(compaction: compaction)
        let (job, files) = try await fixture.finishMixedRecording(in: queue)

        await waitForCompactionIdle(compaction)

        let after = try XCTUnwrap(queue.jobs.first { $0.id == job.id })
        XCTAssertNil(after.mixPath)
        XCTAssertEqual(after.appPath, files.app)
        XCTAssertEqual(after.micPath, files.mic)
    }

    /// With FLAC on too, the mix goes first, so the encoder never sees it;
    /// the tracks become FLAC and the sidecar names them, and still names the
    /// mix as it was.
    func testWithFLACOnTheMixIsRemovedBeforeAnyEncode() async throws {
        let encoded = OSAllocatedUnfairLock<[String]>(initialState: [])
        let steps = RecordingCompactionWorker.Steps.live.with(\.prepare) { source, partial in
            encoded.withLock { $0.append(source.lastPathComponent) }
            try KeptRecordingCompressor().prepare(source: source, partial: partial)
        }
        let compaction = makeDroppingCompaction(steps: steps, flac: true)
        let queue = fixture.makeQueue(compaction: compaction)
        let (_, files) = try await fixture.finishMixedRecording(in: queue)

        await waitForCompactionIdle(compaction)

        XCTAssertEqual(Set(encoded.withLock { $0 }), names([files.app, files.mic]), "the encoder saw the mix")
        let app = try compressedTrack(files.app)
        let mic = try compressedTrack(files.mic)
        XCTAssertEqual(fixture.listedNames, names([app, mic, files.sidecar]))
        XCTAssertEqual(Set(CompactionDisk.recordingNames(in: recordings)), names([app, mic, files.sidecar]))
        let sidecar = try XCTUnwrap(RecordingSidecar.read(from: files.sidecar))
        XCTAssertEqual(sidecar.files, .init(mix: files.mix.lastPathComponent, app: app.lastPathComponent, mic: mic.lastPathComponent))
    }

    // MARK: - The proof

    /// The mix is removed only after a rebuild matched it: the deleter is
    /// called after exactly one proof, and never when the proof failed.
    func testTheMixIsRemovedOnlyAfterTheRebuildMatched() async throws {
        let proofs = OSAllocatedUnfairLock<[Bool]>(initialState: [])
        let removalsAfter = OSAllocatedUnfairLock<[[Bool]]>(initialState: [])
        let steps = RecordingCompactionWorker.Steps.live.with(\.proveMix) { app, mic, mix, delay, folder in
            do {
                try KeptMixProof.prove(app: app, mic: mic, mix: mix, micDelay: delay, in: folder)
                proofs.withLock { $0.append(true) }
            } catch {
                proofs.withLock { $0.append(false) }
                throw error
            }
        }
        let removeMix: (URL) throws -> Void = { url in
            removalsAfter.withLock { $0.append(proofs.withLock { $0 }) }
            try RecordingFileDeleter.unlinkFile(url)
        }
        let compaction = makeDroppingCompaction(steps: steps, removeMix: removeMix)
        let good = try fixture.seedMixedRecording(delay: 0.3)
        let wrong = try fixture.seedMixedRecording(delay: 0.3, sidecarDelay: 0)

        await compaction.run(fixture.compactionContext())

        let outcomes = proofs.withLock { $0 }
        XCTAssertEqual(outcomes.sorted { !$0 && $1 }, [false, true])
        XCTAssertEqual(removalsAfter.withLock { $0 }.count, 1, "one mix removed")
        XCTAssertEqual(removalsAfter.withLock { $0 }.first?.last, true, "removed right after its own proof passed")
        XCTAssertFalse(CompactionDisk.exists(good.files.mix))
        XCTAssertTrue(CompactionDisk.exists(wrong.files.mix))
    }

    /// A sidecar whose delay is one sample off, in either direction, for a
    /// mix built with a positive and with a negative delay: the rebuild
    /// differs, the mix stays listed, and the mark goes, since a difference
    /// repeats on every run.
    func testAMixThatDiffersIsKept() async throws {
        let summaries = OSAllocatedUnfairLock<[RecordingCompactionSummary]>(initialState: [])
        let compaction = makeDroppingCompaction(summaries: summaries)
        var seeded: [(jobID: UUID, files: KeptMixPolicy.Files)] = []
        for delay in [0.3, -0.25] {
            for wrong in [delay + 1.0 / 16000, delay - 1.0 / 16000] {
                try seeded.append(fixture.seedMixedRecording(delay: delay, sidecarDelay: wrong))
            }
        }

        await compaction.run(fixture.compactionContext())

        for (jobID, files) in seeded {
            XCTAssertTrue(CompactionDisk.exists(files.mix))
            XCTAssertTrue(fixture.listedNames.contains(files.mix.lastPathComponent))
            XCTAssertEqual(fixture.savedEntry(of: jobID)?.awaiting, [])
        }
        XCTAssertEqual(summaries.withLock { $0 }.last?.mixesKept, [.mismatch: 4])
    }

    /// The 4096-byte mic file a broken capture leaves: the rebuild throws and
    /// the mix stays.
    func testAMixWhoseTrackCannotBeReadIsKept() async throws {
        let summaries = OSAllocatedUnfairLock<[RecordingCompactionSummary]>(initialState: [])
        let compaction = makeDroppingCompaction(summaries: summaries)
        let (jobID, files) = try fixture.seedMixedRecording()
        try Data(repeating: 0x5A, count: 4096).write(to: files.mic)

        await compaction.run(fixture.compactionContext())

        XCTAssertTrue(CompactionDisk.exists(files.mix))
        XCTAssertEqual(summaries.withLock { $0 }.last?.mixesKept, [.undecodable: 1])
        XCTAssertEqual(fixture.savedEntry(of: jobID)?.awaiting, [], "a track that does not decode is not loaded again")
    }

    /// The proof leaves nothing in its folder, and a run removes a rebuild a
    /// quit left there an hour ago or more, but not a newer one, which a
    /// second copy of the app may be comparing.
    func testTheProofFolderHoldsNoOldRebuild() async throws {
        let compaction = makeDroppingCompaction()
        _ = try fixture.seedMixedRecording()
        let folder = fixture.proofFolder
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let old = folder.appendingPathComponent("old.wav")
        let recent = folder.appendingPathComponent("recent.wav")
        try Data([1]).write(to: old)
        try Data([1]).write(to: recent)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-3700)], ofItemAtPath: old.path)

        await compaction.run(fixture.compactionContext())

        XCTAssertEqual(CompactionDisk.names(in: folder), ["recent.wav"])
    }

    /// One track empty but readable: the mixer returns the other track as the
    /// mix, so does the rebuild, and the mix goes.
    func testAMixWithOneEmptyTrackIsRebuiltAndRemoved() async throws {
        let compaction = makeDroppingCompaction()
        let (_, files) = try fixture.seedMixedRecording(emptyApp: true)

        await compaction.run(fixture.compactionContext())

        XCTAssertFalse(CompactionDisk.exists(files.mix))
        XCTAssertTrue([files.app, files.mic, files.sidecar].allSatisfy(CompactionDisk.exists))
    }

    // MARK: - What keeps every file

    /// A single-track recording: no pair and no sidecar. Kept, mark cleared.
    func testASingleTrackRecordingKeepsItsMix() async throws {
        let compaction = makeDroppingCompaction()
        let (jobID, files) = try fixture.seedMixedRecording()
        fixture.retention.registry.forget([files.app, files.mic, files.sidecar], of: jobID)

        await compaction.run(fixture.compactionContext())

        XCTAssertTrue(CompactionDisk.exists(files.mix))
        XCTAssertEqual(fixture.savedEntry(of: jobID)?.awaiting, [])
    }

    /// An import, even of a whole triple: never registered, never touched.
    func testAnImportedTripleKeepsItsMix() async throws {
        let compaction = makeDroppingCompaction()
        let queue = fixture.makeQueue(compaction: compaction)
        let imported = fixture.tmpDir.appendingPathComponent("imported", isDirectory: true)
        try FileManager.default.createDirectory(at: imported, withIntermediateDirectories: true)
        let files = try RetentionQueueFixture.writeMixedRecording(stem: "20270115_120000_import", in: imported, delay: 0.3)
        queue.enqueue(PipelineJob(
            meetingTitle: "Weekly Sync", appName: "File", mixPath: files.mix, appPath: files.app, micPath: files.mic, micDelay: 0.3,
        ))
        await queue.processNext()
        await waitForCompactionIdle(compaction)

        XCTAssertEqual(queue.jobs.first?.state, .done)
        XCTAssertTrue(files.all.allSatisfy(CompactionDisk.exists))
        XCTAssertTrue(fixture.retention.registry.entries.isEmpty)
    }

    /// An entry marked for FLAC only, from while the option was on, keeps
    /// its mix when the option is switched off later.
    func testAnEntryMarkedForFLACOnlyKeepsItsMixWhenTheOptionGoesOffLater() async throws {
        let compaction = makeDroppingCompaction(flac: true)
        let (_, files) = try fixture.seedMixedRecording(marks: [.flac])

        await compaction.run(fixture.compactionContext())

        XCTAssertTrue(try CompactionDisk.exists(compressedTrack(files.mix)), "the mix was converted, not removed")
    }

    /// An entry an unfinished job holds is skipped whole, mark kept.
    func testAHeldEntryKeepsTheMix() async throws {
        let compaction = makeDroppingCompaction()
        let (jobID, files) = try fixture.seedMixedRecording()

        await compaction.run(fixture.compactionContext(excluded: [RecordingRetentionPolicy.pathKey(files.app)]))

        XCTAssertTrue(CompactionDisk.exists(files.mix))
        XCTAssertEqual(fixture.savedEntry(of: jobID)?.awaiting, [.mixDrop])
    }

    /// A FLAC conversion cut off between its rename and its unlink leaves two
    /// mixes listed: kept, mark kept while the entry is owed FLAC; the FLAC
    /// part then finishes the conversion, and the next proof reads the FLAC
    /// mix and removes it.
    func testTwoListedMixesWaitForTheConversionAndAreProvenAfter() async throws {
        let compaction = makeDroppingCompaction(flac: true)
        let (jobID, files) = try fixture.seedMixedRecording(marks: [.mixDrop, .flac])
        let flacMix = try compressedTrack(files.mix)
        try KeptRecordingCompressor().prepare(source: files.mix, partial: KeptRecordingCompressor.partialURL(for: flacMix))
        try FileManager.default.moveItem(at: KeptRecordingCompressor.partialURL(for: flacMix), to: flacMix)
        fixture.retention.registry.register(jobID: jobID, paths: [flacMix], root: fixture.output, recordedAt: Date())

        // The mix part waits; the FLAC part of the same run finishes the
        // conversion and so resolves the pair.
        await compaction.run(fixture.compactionContext())
        XCTAssertFalse(CompactionDisk.exists(files.mix), "test premise: the FLAC part removed the WAV mix")
        XCTAssertTrue(CompactionDisk.exists(flacMix))
        XCTAssertEqual(fixture.savedEntry(of: jobID)?.awaiting, [.mixDrop])

        await compaction.run(fixture.compactionContext())

        XCTAssertFalse(CompactionDisk.exists(flacMix), "the FLAC mix is proven like the WAV one")
        let tracks = try [compressedTrack(files.app), compressedTrack(files.mic)]
        XCTAssertEqual(fixture.listedNames, names(tracks + [files.sidecar]))
    }

    /// With FLAC not asked for, nothing resolves two listed mixes, so the
    /// mark goes instead of repeating the same skip on every run.
    func testTwoListedMixesWithFLACOffClearTheMark() async throws {
        let compaction = makeDroppingCompaction(flac: false)
        let (jobID, files) = try fixture.seedMixedRecording()
        let flacMix = try compressedTrack(files.mix)
        try FileManager.default.copyItem(at: files.mix, to: flacMix)
        fixture.retention.registry.register(jobID: jobID, paths: [flacMix], root: fixture.output, recordedAt: Date())

        await compaction.run(fixture.compactionContext())

        XCTAssertTrue(CompactionDisk.exists(files.mix) && CompactionDisk.exists(flacMix))
        XCTAssertEqual(fixture.savedEntry(of: jobID)?.awaiting, [])
    }

    /// A listed mix found gone while the entry was being changed (its name
    /// repointed meanwhile) is no removal: nothing is forgotten, the mark
    /// stays.
    func testAMixFoundGoneDuringARenameIsNotForgotten() async throws {
        let gate = StepGate()
        let steps = RecordingCompactionWorker.Steps.live.with(\.fileFacts) { url in
            if url.lastPathComponent.hasSuffix(RecordingFileSuffix.mix) { await gate.pass() }
            return RecordingCompaction.liveFacts(of: url)
        }
        let compaction = makeDroppingCompaction(steps: steps)
        let (jobID, files) = try fixture.seedMixedRecording()
        let run = Task { await compaction.run(fixture.compactionContext()) }
        await waitFor(gate.reached == 1, timeout: .seconds(10))

        let moved = recordings.appendingPathComponent("budget_review" + RecordingFileSuffix.mix)
        try FileManager.default.moveItem(at: files.mix, to: moved)
        fixture.retention.registry.repoint(jobID: jobID, moves: [(files.mix, moved)])
        gate.open()
        await run.value

        XCTAssertTrue(fixture.listedNames.contains(moved.lastPathComponent))
        XCTAssertEqual(fixture.savedEntry(of: jobID)?.awaiting, [.mixDrop])
    }

    // MARK: - During the proof

    /// A rename of the recording while the proof runs (an AI-title rename
    /// after a notes retry): the commit's recheck finds the entry changed, and
    /// the mix stays under its new name, listed, with the mark kept.
    func testARenameDuringTheProofKeepsTheMix() async throws {
        let gate = StepGate()
        let steps = RecordingCompactionWorker.Steps.live.with(\.proveMix) { app, mic, mix, delay, folder in
            try KeptMixProof.prove(app: app, mic: mic, mix: mix, micDelay: delay, in: folder)
            await gate.pass()
        }
        let compaction = makeDroppingCompaction(steps: steps)
        let (jobID, files) = try fixture.seedMixedRecording()
        let run = Task { await compaction.run(fixture.compactionContext()) }
        await waitFor(gate.reached == 1, timeout: .seconds(10))

        let renamed = files.all.map { url in
            url.deletingLastPathComponent().appendingPathComponent(
                url.lastPathComponent.replacingOccurrences(of: "20270115_120000", with: "budget_review"),
            )
        }
        for (from, to) in zip(files.all, renamed) {
            try FileManager.default.moveItem(at: from, to: to)
        }
        fixture.retention.registry.repoint(jobID: jobID, moves: Array(zip(files.all, renamed)))
        gate.open()
        await run.value

        XCTAssertTrue(CompactionDisk.exists(renamed[0]), "the renamed mix is kept")
        XCTAssertEqual(fixture.listedNames, names(renamed))
        XCTAssertEqual(fixture.savedEntry(of: jobID)?.awaiting, [.mixDrop])
    }

    /// A mix written again while the proof runs is not the mix that was
    /// proven: the commit sees its size or time changed and keeps it.
    func testAMixChangedDuringTheProofIsKept() async throws {
        let gate = StepGate()
        let steps = RecordingCompactionWorker.Steps.live.with(\.proveMix) { app, mic, mix, delay, folder in
            try KeptMixProof.prove(app: app, mic: mic, mix: mix, micDelay: delay, in: folder)
            await gate.pass()
        }
        let compaction = makeDroppingCompaction(steps: steps)
        let (jobID, files) = try fixture.seedMixedRecording()
        let run = Task { await compaction.run(fixture.compactionContext()) }
        await waitFor(gate.reached == 1, timeout: .seconds(10))

        try AudioMixer.saveWAV(samples: [Float](repeating: 0.1, count: 8000), sampleRate: 16000, url: files.mix)
        gate.open()
        await run.value

        XCTAssertTrue(CompactionDisk.exists(files.mix), "a mix no proof covered was removed")
        XCTAssertEqual(fixture.savedEntry(of: jobID)?.awaiting, [.mixDrop])
    }

    /// The option switched back on while the proof runs: nothing is removed,
    /// and the mark stays for a run while it is off.
    func testSwitchingTheOptionOnDuringTheProofKeepsTheMix() async throws {
        let gate = StepGate()
        let dropping = OSAllocatedUnfairLock(initialState: true)
        let steps = RecordingCompactionWorker.Steps.live.with(\.proveMix) { app, mic, mix, delay, folder in
            try KeptMixProof.prove(app: app, mic: mic, mix: mix, micDelay: delay, in: folder)
            await gate.pass()
        }
        let compaction = makeDroppingCompaction(steps: steps) { dropping.withLock { $0 } }
        let (jobID, files) = try fixture.seedMixedRecording()
        let run = Task { await compaction.run(fixture.compactionContext()) }
        await waitFor(gate.reached == 1, timeout: .seconds(10))

        dropping.withLock { $0 = false }
        gate.open()
        await run.value

        XCTAssertTrue(CompactionDisk.exists(files.mix))
        XCTAssertEqual(fixture.savedEntry(of: jobID)?.awaiting, [.mixDrop])
    }

    /// The same between the proof and the commit, while the folder is
    /// flushed: the commit turn itself checks the option again.
    func testSwitchingTheOptionOnBeforeTheCommitKeepsTheMix() async throws {
        let dropping = OSAllocatedUnfairLock(initialState: true)
        let steps = RecordingCompactionWorker.Steps.live.with(\.syncFolder) { folder in
            dropping.withLock { $0 = false }
            KeptRecordingCompressor.syncFolder(folder)
        }
        let compaction = makeDroppingCompaction(steps: steps) { dropping.withLock { $0 } }
        let (jobID, files) = try fixture.seedMixedRecording()

        await compaction.run(fixture.compactionContext())

        XCTAssertFalse(dropping.withLock { $0 }, "test premise: the flush ran")
        XCTAssertTrue(CompactionDisk.exists(files.mix))
        XCTAssertEqual(fixture.savedEntry(of: jobID)?.awaiting, [.mixDrop])
    }

    /// A retention pass that comes due while the proof runs keeps the whole
    /// entry: its paths are in work.
    func testARetentionPassDuringTheProofKeepsTheEntry() async throws {
        let gate = StepGate()
        let steps = RecordingCompactionWorker.Steps.live.with(\.proveMix) { app, mic, mix, delay, folder in
            await gate.pass()
            try KeptMixProof.prove(app: app, mic: mic, mix: mix, micDelay: delay, in: folder)
        }
        let compaction = makeDroppingCompaction(steps: steps)
        fixture.retention.heldPaths = { compaction.inWorkPaths }
        let (_, files) = try fixture.seedMixedRecording()
        let run = Task { await compaction.run(fixture.compactionContext()) }
        await waitFor(gate.reached == 1, timeout: .seconds(10))

        fixture.enabled = true
        await fixture.retention.sweep(.init(excludedPaths: { [] }, scopeRoot: nil, securityScope: .live))
        XCTAssertTrue(files.all.allSatisfy(CompactionDisk.exists), "a pass deleted part of a recording in work")
        fixture.enabled = false
        gate.open()
        await run.value

        XCTAssertFalse(CompactionDisk.exists(files.mix), "the run finishes after the pass")
    }

    /// Retention and the storage limit read the registry on the main actor.
    /// The first moment after the unlink that they can run, the listing and
    /// the disk agree: the mix is neither listed and gone nor there unlisted.
    func testTheListingAndTheDiskAgreeTheFirstMomentAnotherPassCanLook() async throws {
        let observed = OSAllocatedUnfairLock<(listed: Bool, exists: Bool)?>(initialState: nil)
        let registry = fixture.retention.registry
        let removeMix: (URL) throws -> Void = { url in
            try RecordingFileDeleter.unlinkFile(url)
            Task { @MainActor in
                let key = RecordingRetentionPolicy.pathKey(url)
                let listed = registry.entries.contains { $0.paths.map(RecordingRetentionPolicy.pathKey).contains(key) }
                observed.withLock { $0 = (listed, CompactionDisk.exists(url)) }
            }
        }
        let compaction = makeDroppingCompaction(removeMix: removeMix)
        _ = try fixture.seedMixedRecording()

        await compaction.run(fixture.compactionContext())
        await waitFor(observed.withLock { $0 } != nil, timeout: .seconds(5))

        let seen = try XCTUnwrap(observed.withLock { $0 })
        XCTAssertFalse(seen.listed, "listed after the unlink, as another pass would have seen it")
        XCTAssertFalse(seen.exists)
    }

    // MARK: - Afterwards

    /// The two tracks go back through an import as one dual job with the
    /// recorded offset, its mix rebuilt for the run, and it completes; with
    /// one empty track too.
    func testAReimportAfterTheMixWentCompletesWithTheRecordedOffset() async throws {
        for emptyApp in [false, true] {
            let mixes = OSAllocatedUnfairLock<[TimeInterval]>(initialState: [])
            let mixTracks: PipelineQueue.MixTracks = { app, mic, output, delay in
                mixes.withLock { $0.append(delay) }
                try PipelineQueue.liveMixTracks(app, mic, output, delay)
            }
            let queue = fixture.makeQueue(mixTracks: mixTracks)
            let compaction = makeDroppingCompaction()
            let (_, files) = try fixture.seedMixedRecording(delay: 0.3, emptyApp: emptyApp)
            await compaction.run(fixture.compactionContext())
            XCTAssertFalse(CompactionDisk.exists(files.mix), "test premise: the mix went")
            let controller = try makeIsolatedPipelineController(initialQueue: queue)

            let ids = controller.enqueueFiles([files.app, files.mic], autoSkipNaming: true)
            await queue.processNext()

            XCTAssertEqual(ids.count, 1, "the pair is one dual-source job")
            let job = try XCTUnwrap(queue.jobs.first { $0.id == ids.first })
            XCTAssertNil(job.mixPath)
            XCTAssertEqual(job.micDelay, 0.3, "the offset from the sidecar")
            XCTAssertEqual(job.state, .done, "empty app track: \(emptyApp)")
            XCTAssertEqual(mixes.withLock { $0 }, [0.3], "the mix rebuilt for the run with the recorded offset")
        }
    }

    /// An AI-title rename of a recording without its mix moves the two
    /// tracks and the sidecar, whose `files` follow the new stem, `files.mix`
    /// included; the registry follows the moves.
    func testTheTitleRenameRewritesTheSidecarOfARecordingWithoutAMix() async throws {
        let compaction = makeDroppingCompaction()
        let queue = fixture.makeQueue(compaction: compaction)
        let (job, files) = try await fixture.finishMixedRecording(in: queue)
        await waitForCompactionIdle(compaction)
        let stem = try XCTUnwrap(job.namingSlug)

        let newStem = queue.renameJobArtifacts(
            jobID: job.id, from: stem, titleSlug: "budget_review", protocolsDir: fixture.protocolsDir,
        )

        XCTAssertNotEqual(newStem, stem)
        let moved = [RecordingFileSuffix.app, RecordingFileSuffix.mic, RecordingSidecar.recordingFilenameSuffix]
            .map { recordings.appendingPathComponent(newStem + $0) }
        XCTAssertTrue(moved.allSatisfy(CompactionDisk.exists))
        XCTAssertFalse([files.app, files.mic, files.sidecar].contains(where: CompactionDisk.exists))
        XCTAssertEqual(fixture.listedNames, names(moved))
        let sidecar = try XCTUnwrap(RecordingSidecar.read(from: moved[2]))
        XCTAssertEqual(sidecar.files, .init(
            mix: newStem + RecordingFileSuffix.mix, app: moved[0].lastPathComponent, mic: moved[1].lastPathComponent,
        ))
        let renamed = try XCTUnwrap(queue.jobs.first { $0.id == job.id })
        XCTAssertNil(renamed.mixPath)
        XCTAssertEqual(renamed.appPath, moved[0])
    }
}
