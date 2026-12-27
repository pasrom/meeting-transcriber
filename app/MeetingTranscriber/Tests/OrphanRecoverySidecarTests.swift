@testable import Audio
import AudioTapLib
@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline
import XCTest

/// A recording recovered from staging takes what the recording sidecar beside
/// its mix says: the mic delay, which at zero shifted the dual-track merge and
/// the echo detector's lag search, and the title, app, participants, start and
/// mute times. Only its own sidecar: one under another stem, or one naming
/// another mix, is not this recording's.
@MainActor
// swiftlint:disable:next attributes balanced_xctest_lifecycle
final class OrphanRecoverySidecarTests: XCTestCase {
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var recordings: URL!

    override func setUp() async throws {
        try await super.setUp()
        recordings = try makeTempDirectory(prefix: "OrphanRecoverySidecarTests").appendingPathComponent("recordings")
        try FileManager.default.createDirectory(at: recordings, withIntermediateDirectories: true)
    }

    /// A dual-source recording in staging, with its sidecar when `delay` is given.
    @discardableResult
    private func stage(
        _ stem: String, delay: TimeInterval? = nil, lasting seconds: TimeInterval = 0, sidecarMix: String? = nil,
    ) throws -> URL {
        for suffix in RecordingFileSuffix.all {
            try Data(repeating: 0xFF, count: 100).write(to: recordings.appendingPathComponent(stem + suffix))
        }
        let mix = recordings.appendingPathComponent(stem + RecordingFileSuffix.mix)
        if let delay {
            let started = Date()
            try RecordingSidecar(
                title: "Standup", appName: "Teams", startedAt: started, stoppedAt: started.addingTimeInterval(seconds),
                participants: [], micDelaySeconds: delay, trigger: .auto,
                mixFilename: sidecarMix ?? mix.lastPathComponent,
                appFilename: stem + RecordingFileSuffix.app, micFilename: stem + RecordingFileSuffix.mic,
            ).write(to: XCTUnwrap(RecordingSidecar.recordingSidecarURL(besideMix: mix)))
        }
        return mix
    }

    /// The recovered jobs' mic delays, keyed by mix file name.
    private func recoveredDelays() async -> [String: TimeInterval] {
        let queue = PipelineQueue(logDir: recordings.deletingLastPathComponent(), stagingDir: recordings)
        await queue.recoverOrphanedRecordings(recordingsDir: recordings)
        return Dictionary(uniqueKeysWithValues: queue.jobs.compactMap { job in
            job.mixPath.map { ($0.lastPathComponent, job.micDelay) }
        })
    }

    private func recoveredJob() async throws -> PipelineJob {
        let queue = PipelineQueue(logDir: recordings.deletingLastPathComponent(), stagingDir: recordings)
        await queue.recoverOrphanedRecordings(recordingsDir: recordings)
        XCTAssertEqual(queue.jobs.count, 1)
        return try XCTUnwrap(queue.jobs.first)
    }

    /// A dual-source recording whose job was lost, with the sidecar the watch
    /// loop wrote for it.
    private func stageStoppedRecording(
        title: MeetingTitle, startedAt: Date = Date(timeIntervalSince1970: 1_797_000_000), muted: [MicMuteInterval] = [],
    ) throws {
        let mix = try stage("20260311_090000")
        RecordingSidecar.writeRecordingSidecar(
            for: RecordingResult(
                mixPath: mix, appPath: recordings.appendingPathComponent("20260311_090000_app.wav"),
                micPath: recordings.appendingPathComponent("20260311_090000_mic.wav"), micDelay: 0,
                recordingStartDate: startedAt, recordingStopDate: startedAt.addingTimeInterval(600), micMuteIntervals: muted,
            ),
            title: title, appName: "Microsoft Teams", trigger: .auto, participants: ["Speaker A", "Speaker B"],
        )
    }

    func testARecordingWhoseJobWasLostKeepsWhatItsSidecarSays() async throws {
        let startedAt = Date(timeIntervalSince1970: 1_797_000_000)
        try stageStoppedRecording(
            title: MeetingTitle(text: "Weekly Sync", origin: .meeting), startedAt: startedAt,
            muted: [MicMuteInterval(start: 1, end: 2)],
        )

        let job = try await recoveredJob()

        XCTAssertEqual(job.meetingTitle, "Weekly Sync")
        XCTAssertEqual(job.promptTitle, "Weekly Sync")
        XCTAssertEqual(job.appName, "Microsoft Teams")
        XCTAssertEqual(job.participants, ["Speaker A", "Speaker B"])
        XCTAssertEqual(job.meetingStartTime, startedAt)
        XCTAssertEqual(job.micMuteIntervals, [MicMuteInterval(start: 1, end: 2)])
        XCTAssertNil(job.capture, "a hook would take the recovered recording for a second one")
    }

    /// The name the app made up still names the job, and never the notes.
    func testAPlaceholderTitleFromTheSidecarStaysOutOfThePrompt() async throws {
        try stageStoppedRecording(title: MeetingTitle(text: "Microsoft Teams Call", origin: .placeholder))

        let job = try await recoveredJob()

        XCTAssertEqual(job.meetingTitle, "Microsoft Teams Call")
        XCTAssertNil(job.promptTitle)
    }

    /// A sidecar from before `titleOrigin` does not vouch for its title.
    func testATitleFromAnOlderSidecarStaysOutOfThePrompt() async throws {
        try stage("20260311_090000", delay: 0)

        let job = try await recoveredJob()

        XCTAssertEqual(job.meetingTitle, "Standup")
        XCTAssertNil(job.promptTitle)
    }

    /// The end-to-end lanes tell which recording a recovered job came from by
    /// this line, since its title is the meeting's.
    func testTheEventLogNamesTheRecoveredRecording() async throws {
        try stage("20260311_090000", delay: 0)

        let job = try await recoveredJob()

        let recovered = try recoveredEntry()
        XCTAssertEqual(recovered["job_id"], job.id.uuidString)
        XCTAssertEqual(recovered["recording"], "20260311_090000")
    }

    /// A file put into staging by hand can be named after its meeting, and the
    /// event log holds no names.
    func testTheEventLogLeavesOutANameThatIsNoRecorderStamp() async throws {
        try stage("20260311_090000_Weekly Sync", delay: 0)

        let job = try await recoveredJob()

        let recovered = try recoveredEntry()
        XCTAssertEqual(recovered["job_id"], job.id.uuidString)
        XCTAssertNil(recovered["recording"])
    }

    private func recoveredEntry() throws -> [String: String] {
        let log = PipelineEventLog(logDir: recordings.deletingLastPathComponent()).path
        let entries = try String(contentsOf: log, encoding: .utf8).split(separator: "\n")
            .map { try JSONDecoder().decode([String: String].self, from: Data($0.utf8)) }
        return try XCTUnwrap(entries.first { $0["event"] == "recovered" })
    }

    func testARecoveredRecordingTakesItsMicDelayFromTheStagingSidecar() async throws {
        let mix = try stage("20260311_090000", delay: 0.375)

        let delays = await recoveredDelays()

        XCTAssertEqual(delays[mix.lastPathComponent], 0.375)
    }

    /// A long delay is real when the recording was long enough for it, and a
    /// damaged one shifts the merge no less than a wrong one.
    func testALongDelayIsTakenOnlyWhenTheRecordingHadRoomForIt() async throws {
        let late = try stage("20260311_090000", delay: 95.5, lasting: 600)
        let impossible = try stage("20260311_100000", delay: 7200, lasting: 600)

        let delays = await recoveredDelays()

        XCTAssertEqual(delays[late.lastPathComponent], 95.5)
        XCTAssertEqual(delays[impossible.lastPathComponent], 0)
    }

    func testARecoveredRecordingWithoutASidecarKeepsDelayZero() async throws {
        let mix = try stage("20260311_090000")

        let delays = await recoveredDelays()

        XCTAssertEqual(delays[mix.lastPathComponent], 0)
    }

    func testAnUnreadableSidecarKeepsDelayZero() async throws {
        let mix = try stage("20260311_090000")
        try Data("not json".utf8).write(to: XCTUnwrap(RecordingSidecar.recordingSidecarURL(besideMix: mix)))

        let delays = await recoveredDelays()

        XCTAssertEqual(delays[mix.lastPathComponent], 0)
    }

    func testAnOrphanNeverTakesAnotherStemsSidecar() async throws {
        let withSidecar = try stage("20260311_090000", delay: 0.375)
        let without = try stage("20260311_100000")
        // Beside the second mix under its name, but written for the first one.
        let foreign = try stage("20260311_110000", delay: 0.5, sidecarMix: withSidecar.lastPathComponent)

        let queue = PipelineQueue(logDir: recordings.deletingLastPathComponent(), stagingDir: recordings)
        await queue.recoverOrphanedRecordings(recordingsDir: recordings)
        let jobs = Dictionary(uniqueKeysWithValues: queue.jobs.map { ($0.mixPath?.lastPathComponent ?? "", $0) })
        let delays = jobs.mapValues(\.micDelay)

        XCTAssertEqual(delays[withSidecar.lastPathComponent], 0.375)
        XCTAssertEqual(delays[without.lastPathComponent], 0)
        XCTAssertEqual(delays[foreign.lastPathComponent], 0, "a sidecar that names another mix is not this recording's")
        XCTAssertEqual(jobs[foreign.lastPathComponent]?.meetingTitle, "Recovered Recording (20260311_110000)")
    }

    /// The scan reads staging, which never holds a compressed track; one that
    /// is there anyway (copied in by hand) is not taken for a finished
    /// recording waiting for its job.
    func testTheStagingScanDoesNotAdoptACompressedMix() async throws {
        for suffix in RecordingFileSuffix.compressed {
            try Data(repeating: 0xFF, count: 100).write(to: recordings.appendingPathComponent("20260311_090000" + suffix))
        }

        let delays = await recoveredDelays()

        XCTAssertEqual(delays, [:])
    }
}
