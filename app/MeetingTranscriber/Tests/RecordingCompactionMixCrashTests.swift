@testable import Audio
@testable import MeetingTranscriber
import os
@testable import Pipeline
import XCTest

/// What a kill at each step of a run with "Keep combined recording" off and
/// FLAC on leaves, taken from the real run as in `RecordingCompactionCrashTests`:
/// after the mix proof, after the mix's unlink (before it is forgotten), and
/// at every step of the two tracks' conversion that follows. Each copy is put
/// back and checked as the next launch finds it.
@MainActor
final class RecordingCompactionMixCrashTests: XCTestCase {
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var fixture: RetentionQueueFixture!

    override func setUp() async throws {
        try await super.setUp()
        fixture = try RetentionQueueFixture(tmpDir: makeTempDirectory(prefix: "compaction_mix_crash"))
        fixture.enabled = false
    }

    override func tearDown() async throws {
        fixture = nil
        try await super.tearDown()
    }

    private func captureCrashStates() async throws -> [CrashSnapshot] {
        let snapshots = OSAllocatedUnfairLock<[CrashSnapshot]>(initialState: [])
        let recordings = fixture.recordingsDir
        let registryFile = fixture.registryFile
        let stash = fixture.tmpDir.appendingPathComponent("stash", isDirectory: true)
        @Sendable
        func capture(_ name: String) {
            guard let snapshot = try? CrashSnapshot.capture(
                name, recordings: recordings, registryFile: registryFile, stashRoot: stash,
            ) else { return }
            snapshots.withLock { $0.append(snapshot) }
        }
        let steps = RecordingCompactionWorker.Steps.live
            .with(\.proveMix) { app, mic, mix, delay, folder in
                try KeptMixProof.prove(app: app, mic: mic, mix: mix, micDelay: delay, in: folder)
                capture("after proof")
            }
            .with(\.prepare) { source, partial in
                try KeptRecordingCompressor().prepare(source: source, partial: partial)
                capture("after prepare \(source.lastPathComponent)")
            }
            .with(\.unlink) { url in
                capture("after rename \(url.lastPathComponent)")
                try RecordingFileDeleter.unlinkFile(url)
                capture("after unlink \(url.lastPathComponent)")
            }
        let rename: (URL, URL) throws -> Void = { from, to in
            capture("after register \(to.lastPathComponent)")
            try RecordingCompaction.renameExclusive(from, to)
        }
        let removeMix: (URL) throws -> Void = { url in
            try RecordingFileDeleter.unlinkFile(url)
            capture("after mix unlink")
        }
        let compaction = fixture.makeCompaction(steps: steps, dropsMix: { true }, rename: rename, removeMix: removeMix)
        let queue = fixture.makeQueue(compaction: compaction)
        _ = try await fixture.finishMixedRecording(in: queue)
        await waitForCompactionIdle(compaction)
        let taken = snapshots.withLock { $0 }
        XCTAssertEqual(taken.map(\.name).prefix(2), ["after proof", "after mix unlink"])
        XCTAssertEqual(taken.count, 10, "two for the mix, four per track for two tracks")
        return taken
    }

    private func relaunchedCompaction(on registry: RecordingRetentionRegistry) -> RecordingCompaction {
        let compaction = RecordingCompaction(
            registry: registry, isEnabled: { true }, dropsMix: { true },
            retentionSettings: { RecordingRetentionSettings(enabled: false, days: 0) },
            proofFolder: fixture.proofFolder,
        )
        compaction.codecStatus = .available
        return compaction
    }

    private func visible(_ names: [String]) -> Set<String> {
        Set(names.filter { !$0.hasPrefix(".") })
    }

    /// At every crash point no file of the recording is unlisted, and a due
    /// retention pass leaves nothing of it but, at most, a hidden partial.
    func testEveryCrashPointLeavesEveryFileListedAndAllOfItDeletable() async throws {
        for snapshot in try await captureCrashStates() {
            try snapshot.restore()
            let names = CompactionDisk.recordingNames(in: fixture.recordingsDir)
            XCTAssertEqual(
                visible(names).subtracting(CompactionDisk.listedNames(at: fixture.registryFile)), [],
                "\(snapshot.name): unlisted files",
            )
            XCTAssertTrue(names.contains { $0.hasSuffix("_app.wav") || $0.hasSuffix("_app.flac") }, "\(snapshot.name): app track")
            XCTAssertTrue(names.contains { $0.hasSuffix("_mic.wav") || $0.hasSuffix("_mic.flac") }, "\(snapshot.name): mic track")

            let registry = RecordingRetentionRegistry(path: fixture.registryFile)
            let retention = RecordingRetention(registry: registry) { RecordingRetentionSettings(enabled: true, days: 0) }
            await retention.sweep(.init(excludedPaths: { [] }, scopeRoot: nil, securityScope: .live))

            let left = CompactionDisk.recordingNames(in: fixture.recordingsDir)
            XCTAssertEqual(visible(left), [], "\(snapshot.name): a due pass left part of the recording")
        }
    }

    /// From every crash point the next run ends with the two FLAC tracks and
    /// the sidecar, all listed, no mix, and no mark.
    func testASecondRunFinishesWhatACrashLeft() async throws {
        let states = try await captureCrashStates()
        let expected = Set(CompactionDisk.recordingNames(in: fixture.recordingsDir))
        XCTAssertEqual(expected.count, 3, "test premise: two FLAC tracks and the sidecar")
        XCTAssertFalse(expected.contains { RecordingFileSuffix.keptTrack(of: $0)?.suffix == RecordingFileSuffix.mix })
        for snapshot in states {
            try snapshot.restore()
            let compaction = relaunchedCompaction(on: RecordingRetentionRegistry(path: fixture.registryFile))

            await compaction.run(fixture.compactionContext())

            XCTAssertEqual(Set(CompactionDisk.recordingNames(in: fixture.recordingsDir)), expected, "\(snapshot.name)")
            XCTAssertEqual(CompactionDisk.listedNames(at: fixture.registryFile), expected, "\(snapshot.name): listing")
            XCTAssertEqual(CompactionDisk.entries(at: fixture.registryFile).first?.awaiting, [], "\(snapshot.name): mark")
        }
    }
}
