@testable import Audio
import AudioTapLib
@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline
import XCTest

/// "Keep combined recording" off on the production path end to end: the
/// recorder writes the tracks and the mix (`DualSourceRecorder.buildRecording`
/// at the live capture format, with the microphone first so the app track is
/// padded), the sidecar and the job are made as the watch loop makes them,
/// stage 3 relocates and registers everything, and the compactor removes
/// the mix. Nothing here builds the mix with the function the proof uses.
@MainActor
final class KeptMixProductionPathTests: XCTestCase {
    /// The microphone first, as on every dual recording now: the app track
    /// is padded and the sidecar's delay is zero.
    func testARecorderRecordingWithAMicLeadLosesItsMixAfterItsJobIsDone() async throws {
        try await assertMixRemoved(rawDelay: -0.25, reported: 0)
    }

    /// The app first: the delay reaches the sidecar as measured and the
    /// mixer shifts the mic by it.
    func testARecorderRecordingWithAPositiveDelayLosesItsMixAfterItsJobIsDone() async throws {
        try await assertMixRemoved(rawDelay: 0.3, reported: 0.3)
    }

    private func assertMixRemoved(rawDelay: TimeInterval, reported: TimeInterval) async throws {
        let fixture = try RetentionQueueFixture(tmpDir: makeTempDirectory(prefix: "kept_mix_production"))
        fixture.enabled = false
        let stem = "20270115_120000_live"
        let rate = AudioConstants.targetSampleRate
        let appTemp = fixture.staging.appendingPathComponent(stem + RecordingFileSuffix.appRaw)
        try writeRawFloat32(EchoTestAudio.gatedBursts(seconds: 3, rate: rate, channels: 1, seed: 21), to: appTemp)
        let micWav = fixture.staging.appendingPathComponent(stem + RecordingFileSuffix.mic)
        try AudioMixer.saveWAV(
            samples: EchoTestAudio.gatedBursts(seconds: 3, rate: rate, channels: 1, seed: 22), sampleRate: rate, url: micWav,
        )
        // The live recorder's format: the app tap already resampled to the
        // target rate, mono.
        let recording = try DualSourceRecorder.buildRecording(
            from: AudioCaptureResult(
                appAudioFileURL: appTemp, micAudioFileURL: micWav, actualSampleRate: rate, actualChannels: 1, micDelay: rawDelay,
            ),
            recordingsDir: fixture.staging, timestamp: stem, recordingStartDate: Date(timeIntervalSince1970: 1_780_000_000),
            format: CaptureFormat(requestedChannels: 1, requestedRate: rate, targetRate: rate),
        )
        XCTAssertEqual(recording.micDelay, reported, "test premise: the delay the recorder reports")
        // As `WatchLoop.enqueueRecording` does.
        RecordingSidecar.writeRecordingSidecar(
            for: recording, title: MeetingTitle(text: "Weekly Sync", origin: .meeting), appName: "Teams", trigger: .auto, participants: [],
        )
        let compaction = fixture.makeCompaction(isEnabled: { false }, dropsMix: { true })
        let queue = fixture.makeQueue(compaction: compaction)
        let job = PipelineJob(
            meetingTitle: "Weekly Sync", appName: "Teams",
            mixPath: recording.mixPath, appPath: recording.appPath, micPath: recording.micPath,
            micDelay: recording.micDelay, meetingStartTime: recording.recordingStartDate,
        )

        queue.enqueue(job)
        await queue.processNext()
        let finished = try XCTUnwrap(queue.jobs.first { $0.id == job.id })
        XCTAssertEqual(finished.state, .done)
        await waitForCompactionIdle(compaction)

        let done = try XCTUnwrap(queue.jobs.first { $0.id == job.id })
        let app = try XCTUnwrap(done.appPath)
        let mic = try XCTUnwrap(done.micPath)
        XCTAssertNil(done.mixPath)
        let slug = try XCTUnwrap(done.namingSlug)
        let mix = fixture.recordingsDir.appendingPathComponent(slug + RecordingFileSuffix.mix)
        let sidecar = fixture.recordingsDir.appendingPathComponent(slug + RecordingSidecar.recordingFilenameSuffix)
        XCTAssertFalse(CompactionDisk.exists(mix), "the recorder's mix is still there")
        XCTAssertTrue([app, mic, sidecar].allSatisfy(CompactionDisk.exists))
        XCTAssertEqual(fixture.listedNames, Set([app, mic, sidecar].map(\.lastPathComponent)))
        XCTAssertEqual(CompactionDisk.names(in: fixture.staging).filter { $0.hasPrefix(stem) }, [], "staging is empty")
        XCTAssertEqual(RecordingSidecar.read(from: sidecar)?.micDelaySeconds, reported)
    }
}
