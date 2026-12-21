@testable import Audio
@testable import MeetingTranscriber
@testable import Pipeline
import XCTest

/// Two-track recordings whose mix is what `AudioMixer.mix` makes of their
/// tracks, as the recorder leaves them: the fixtures the mix proof can pass on.
@MainActor
extension RetentionQueueFixture {
    /// Write a two-track recording named `stem` into `dir`: 16-bit app and
    /// mic tracks of bursts that open and close the echo gate, their mix
    /// built with `delay`, and a recording sidecar whose delay is
    /// `sidecarDelay` (by default the one the mix was built with). An
    /// `emptyApp` recording has an app track with no frames.
    static func writeMixedRecording(
        stem: String, in dir: URL, delay: TimeInterval, sidecarDelay: TimeInterval? = nil, emptyApp: Bool = false,
    ) throws -> KeptMixPolicy.Files {
        let files = KeptMixPolicy.Files(
            mix: dir.appendingPathComponent(stem + RecordingFileSuffix.mix),
            app: dir.appendingPathComponent(stem + RecordingFileSuffix.app),
            mic: dir.appendingPathComponent(stem + RecordingFileSuffix.mic),
            sidecar: dir.appendingPathComponent(stem + RecordingSidecar.recordingFilenameSuffix),
        )
        let app = emptyApp ? [] : EchoTestAudio.gatedBursts(seconds: 3, rate: 16000, channels: 1, seed: 11)
        try AudioMixer.saveWAV(samples: app, sampleRate: 16000, url: files.app)
        try AudioMixer.saveWAV(
            samples: EchoTestAudio.gatedBursts(seconds: 3, rate: 16000, channels: 1, seed: 12), sampleRate: 16000, url: files.mic,
        )
        try AudioMixer.mix(appAudioPath: files.app, micAudioPath: files.mic, outputPath: files.mix, micDelay: delay)
        try RecordingSidecar.writeTestRecordingSidecar(besideMix: files.mix, micDelay: sidecarDelay ?? delay)
        return files
    }

    /// Such a recording in staging, as a job the queue relocates.
    func makeMixedRecordedJob(delay: TimeInterval, sidecarDelay: TimeInterval? = nil) throws -> PipelineJob {
        let files = try Self.writeMixedRecording(
            stem: "20270115_120000_\(UUID().uuidString.prefix(6))", in: staging, delay: delay, sidecarDelay: sidecarDelay,
        )
        var job = PipelineJob(
            meetingTitle: "Weekly Sync", appName: "Teams",
            mixPath: files.mix, appPath: files.app, micPath: files.mic, micDelay: delay,
        )
        job.meetingStartTime = Date(timeIntervalSince1970: 1_780_000_000)
        return job
    }

    /// Run such a recording through `queue` to `.done` and return the job
    /// and its four relocated files.
    func finishMixedRecording(
        in queue: PipelineQueue, delay: TimeInterval = 0.3,
    ) async throws -> (job: PipelineJob, files: KeptMixPolicy.Files) {
        let job = try makeMixedRecordedJob(delay: delay)
        queue.enqueue(job)
        await queue.processNext()
        let finished = try XCTUnwrap(queue.jobs.first { $0.id == job.id })
        XCTAssertEqual(finished.state, .done)
        let mix = try XCTUnwrap(finished.mixPath)
        let files = try KeptMixPolicy.Files(
            mix: mix, app: XCTUnwrap(finished.appPath), mic: XCTUnwrap(finished.micPath),
            sidecar: XCTUnwrap(RecordingSidecar.recordingSidecarURL(besideMix: mix)),
        )
        return (finished, files)
    }

    /// Such a recording written straight into the output folder's
    /// recordings folder and registered with `marks`, as a finished job
    /// leaves it, for a run outside any queue.
    func seedMixedRecording(
        delay: TimeInterval = 0.3, sidecarDelay: TimeInterval? = nil, emptyApp: Bool = false,
        marks: Set<CompactionKind> = [.mixDrop],
    ) throws -> (jobID: UUID, files: KeptMixPolicy.Files) {
        try FileManager.default.createDirectory(at: recordingsDir, withIntermediateDirectories: true)
        let jobID = UUID()
        let files = try Self.writeMixedRecording(
            stem: "20270115_120000_\(PipelineJob.shortID(for: jobID))", in: recordingsDir,
            delay: delay, sidecarDelay: sidecarDelay, emptyApp: emptyApp,
        )
        let registry = retention.registry
        registry.register(jobID: jobID, paths: files.all, root: output, recordedAt: Date(timeIntervalSince1970: 1_780_000_000))
        // Written, so a due retention pass would delete the recording.
        let notes = output.appendingPathComponent("\(PipelineJob.shortID(for: jobID)).md")
        try Data("# Notes".utf8).write(to: notes)
        registry.markEligible(jobID: jobID, output: notes, at: Date())
        for kind in marks {
            registry.markAwaiting(kind, jobID: jobID, root: output)
        }
        return (jobID, files)
    }

    /// The registry's entry for `jobID`, as saved.
    func savedEntry(of jobID: UUID) -> RetainedRecording? {
        CompactionDisk.entries(at: registryFile).first { $0.jobID == jobID }
    }
}
