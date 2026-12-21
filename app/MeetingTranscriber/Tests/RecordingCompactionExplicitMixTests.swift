@testable import MeetingTranscriber
@testable import Pipeline
import XCTest

/// "Compress Existing Recordings" queued together with the automatic
/// requests of a meeting that finished with "Keep combined recording" off:
/// the mix goes first, only while the option is off and only after its proof,
/// and the user's run converts the tracks after it.
@MainActor
final class RecordingCompactionExplicitMixTests: XCTestCase {
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var fixture: RetentionQueueFixture!

    override func setUp() async throws {
        try await super.setUp()
        fixture = try RetentionQueueFixture(tmpDir: makeTempDirectory(prefix: "compaction_explicit_mix"))
        fixture.enabled = false
    }

    override func tearDown() async throws {
        fixture = nil
        try await super.tearDown()
    }

    /// Queue the user's run and then the automatic requests behind a run
    /// held at its sweep, so all three wait together, and let them run. The
    /// FLAC setting is off, so only the user's run converts.
    private func runTheUsersRunWithTheAutomaticRequests(dropsMix: Bool) async -> RecordingCompaction {
        let hold = FirstSweepHold()
        let compaction = fixture.makeCompaction(steps: hold.steps, isEnabled: { false }, dropsMix: { dropsMix })
        let first = Task { await compaction.run(fixture.compactionContext(), requests: [.awaiting(.flac)]) }
        await waitFor(hold.sweeps == 1, timeout: .seconds(10))
        let users = Task { await compaction.run(fixture.compactionContext(), requests: [.everyEntry]) }
        await waitFor(compaction.requestedRun == .waiting, timeout: .seconds(5))
        let automatic = Task { await compaction.run(fixture.compactionContext()) }
        for _ in 0 ..< 5 {
            await Task.yield()
        }
        hold.release()
        _ = await (first.value, users.value, automatic.value)
        return compaction
    }

    /// The option off and the proof passing: the mix is removed before the
    /// user's run encodes anything, so only the two tracks are converted.
    func testTheMixGoesFirstAndTheUsersRunConvertsTheTracksAfter() async throws {
        let (jobID, files) = try fixture.seedMixedRecording()

        let compaction = await runTheUsersRunWithTheAutomaticRequests(dropsMix: true)

        XCTAssertFalse(CompactionDisk.exists(files.mix), "the mix the tracks rebuild was kept")
        XCTAssertFalse(try CompactionDisk.exists(compressedTrack(files.mix)), "the mix was encoded before its proof")
        for track in [files.app, files.mic] {
            XCTAssertFalse(CompactionDisk.exists(track), "a WAV track survived")
            XCTAssertTrue(try CompactionDisk.exists(compressedTrack(track)), "a track was not converted")
        }
        XCTAssertEqual(compaction.lastRequestedRun?.compressed, 2, "the user's run ran before the mix drop")
        XCTAssertEqual(fixture.retention.registry.entry(of: jobID, under: fixture.output)?.awaiting, [])
    }

    /// The option switched back on: the mix drop a finished meeting was
    /// marked for does not run, and the user's run converts the mix too.
    func testWithTheOptionOnTheUsersRunConvertsTheMixAndKeepsIt() async throws {
        let (_, files) = try fixture.seedMixedRecording()

        let compaction = await runTheUsersRunWithTheAutomaticRequests(dropsMix: false)

        XCTAssertTrue(try CompactionDisk.exists(compressedTrack(files.mix)), "the mix went with the option on")
        XCTAssertEqual(compaction.lastRequestedRun?.compressed, 3)
    }

    /// The option off but the proof failing (the sidecar's delay is not the
    /// one the mix was built with): the mix stays and is converted with the
    /// tracks.
    func testAMixWhoseProofFailsIsKeptAndConverted() async throws {
        let (_, files) = try fixture.seedMixedRecording(delay: 0.3, sidecarDelay: 0)

        let compaction = await runTheUsersRunWithTheAutomaticRequests(dropsMix: true)

        XCTAssertTrue(try CompactionDisk.exists(compressedTrack(files.mix)), "a mix its tracks do not rebuild went")
        XCTAssertFalse(CompactionDisk.exists(files.mix), "the kept mix was not converted")
        XCTAssertEqual(compaction.lastRequestedRun?.compressed, 3)
    }
}
