@testable import Audio
import AudioTapLib
@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline
@testable import SpeechProcessing
import XCTest

/// A reimport carries the sidecar's mute times only with a mic track. Without
/// one the single-source branch transcribes the mix, which holds the far end,
/// and those times would silence it.
@MainActor
final class MicMuteReimportTests: XCTestCase {
    // swiftlint:disable:previous balanced_xctest_lifecycle
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var tmpDir: URL!
    private let muted = [MicMuteInterval(start: 0, end: 30)]

    override func setUp() async throws {
        try await super.setUp()
        tmpDir = try makeTempDirectory(prefix: "mic-mute-reimport")
    }

    /// Imports the given suffixes of an app recording `m`, whose sidecar holds
    /// a mute over the whole of it.
    private func importing(
        _ suffixes: [String], engine: MockEngine = MockEngine(), appFilename: String? = "m_app.wav",
        micDelay: TimeInterval = 0, lasting seconds: TimeInterval = 0, micSeconds: Int = 30,
    ) throws -> PipelineController {
        let suite = "MicMuteReimportTests-\(UUID().uuidString)"
        let settings = try AppSettings(defaults: XCTUnwrap(DefaultsSuite.open(suite)), defaultOutputDir: tmpDir)
        addTeardownBlock { DefaultsSuite.remove(suite) }
        let controller = PipelineController(
            settings: settings, notifier: RecordingNotifier(),
            queueEnvironment: IsolatedQueueEnvironment.make(logDir: tmpDir, initialQueue: PipelineQueue(
                engine: engine, diarizationFactory: { MockDiarization() },
                protocolGeneratorFactory: { MockProtocolGen() }, outputDir: tmpDir, logDir: tmpDir,
                stagingDir: tmpDir.appendingPathComponent("staging"),
                diarizeEnabled: false, echoDedupEnabled: switchedOff,
            )),
        )
        let urls = suffixes.map { tmpDir.appendingPathComponent("m" + $0) }
        for url in urls {
            let length = url.lastPathComponent == "m_mic.wav" ? micSeconds : 30
            try AudioMixer.saveWAV(
                samples: [Float](repeating: 0.05, count: length * AudioConstants.targetSampleRate),
                sampleRate: AudioConstants.targetSampleRate, url: url,
            )
        }
        let started = Date()
        try RecordingSidecar(
            title: "t", appName: "Teams", startedAt: started, stoppedAt: started.addingTimeInterval(seconds),
            participants: [], micDelaySeconds: micDelay, trigger: .manual, mixFilename: "m_mix.wav",
            appFilename: appFilename, micFilename: "m_mic.wav", micMuteIntervals: muted,
        ).write(toDirectory: tmpDir, basename: "m")

        controller.enqueueFiles(urls)
        return controller
    }

    func testALongDelayIsTakenOnlyWhenTheRecordingHadRoomForIt() throws {
        let tracks = [RecordingFileSuffix.app, RecordingFileSuffix.mic]
        for (recorded, taken) in [(95.5, 95.5), (-95.5, -95.5), (7200, 0), (-7200, 0)] {
            let job = try XCTUnwrap(importing(tracks, micDelay: recorded, lasting: 600).queue.jobs.first)
            XCTAssertEqual(job.micDelay, taken, "\(recorded)")
        }
    }

    /// The clock was set back while it recorded, so the dates leave no room,
    /// but the app track runs 20 s longer than the microphone's.
    func testADelayTheTracksHaveRoomForSurvivesAClockSetBack() throws {
        let job = try XCTUnwrap(
            importing([RecordingFileSuffix.app, RecordingFileSuffix.mic], micDelay: 20, lasting: 0, micSeconds: 10).queue.jobs.first,
        )
        XCTAssertEqual(job.micDelay, 20)
    }

    /// Shorter than the recording, but both tracks span all of it.
    func testADelayTheTracksLeaveNoRoomForIsRefused() throws {
        for bogus in [20.0, -20] {
            let job = try XCTUnwrap(
                importing([RecordingFileSuffix.app, RecordingFileSuffix.mic], micDelay: bogus, lasting: 30).queue.jobs.first,
            )
            XCTAssertEqual(job.micDelay, 0, "\(bogus)")
        }
    }

    /// The `_mic.wav` did not arrive: the app text survives and no mute is shown.
    func testAppTrackWithoutAMicTrackKeepsTheFarEnd() async throws {
        let engine = MockEngine()
        engine.segmentsToReturn = [TimestampedSegment(start: 11, end: 13, text: "far end speaking")]
        let controller = try importing([RecordingFileSuffix.mix, RecordingFileSuffix.app], engine: engine)
        let job = try XCTUnwrap(controller.queue.jobs.first)
        XCTAssertNotNil(job.appPath, "test premise: the app track was imported")
        XCTAssertNil(job.micPath, "test premise: the mic track was not")

        await controller.queue.processNext()
        let finished = try XCTUnwrap(controller.queue.job(withID: job.id))
        let transcript = try String(contentsOf: XCTUnwrap(finished.transcriptPath), encoding: .utf8)

        XCTAssertNotEqual(finished.state, .error)
        XCTAssertTrue(transcript.contains("far end speaking"))
        XCTAssertFalse(transcript.contains("Mic muted"))
    }

    /// A lone `_mix.wav` is a paired group too, so it reads the sidecar.
    func testOnlyTheMixCarriesNoMuteTimes() throws {
        let job = try XCTUnwrap(importing([RecordingFileSuffix.mix]).queue.jobs.first)
        XCTAssertTrue(job.micMuteSpansOnTranscript.isEmpty)
    }

    /// The `_app.wav` did not arrive: the mix holds the far end and is what gets transcribed.
    func testMixAndMicOfAnAppRecordingCarryNoMuteTimes() throws {
        let job = try XCTUnwrap(importing([RecordingFileSuffix.mix, RecordingFileSuffix.mic]).queue.jobs.first)
        XCTAssertNotNil(job.micPath, "test premise: the mic track was imported")
        XCTAssertTrue(job.micMuteSpansOnTranscript.isEmpty)
    }

    /// A microphone-only recording has no app track to go missing: its mix is the mic track.
    func testMixAndMicOfAMicOnlyRecordingCarryTheMuteTimes() throws {
        let controller = try importing([RecordingFileSuffix.mix, RecordingFileSuffix.mic], appFilename: nil)
        XCTAssertEqual(try XCTUnwrap(controller.queue.jobs.first).micMuteSpansOnTranscript, muted)
    }

    func testBothTracksCarryTheMuteTimes() throws {
        let job = try XCTUnwrap(importing([RecordingFileSuffix.app, RecordingFileSuffix.mic]).queue.jobs.first)
        XCTAssertEqual(job.micMuteSpansOnTranscript, muted)
    }
}
