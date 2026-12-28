@testable import Audio
@testable import MeetingTranscriber
@testable import Pipeline
import XCTest

/// A record-only write that committed but could not remove its staging files
/// tells the user, on both the normal and the quit path, and does not write
/// the recording again at the next launch, whose orphan scan finds the mix.
@MainActor
final class RecordOnlyStagingKeptTests: XCTestCase {
    private func makeLoop(notifier: RecordingNotifier, queue: PipelineQueue? = nil) async throws -> WatchLoop {
        let staging = try makeTempDirectory(prefix: "record_only_kept_staging")
        let output = try makeTempDirectory(prefix: "record_only_kept_output")
        let mix = staging.appendingPathComponent("20260311_140000_mix.wav")
        try AudioMixer.saveWAV(samples: [Float](repeating: 0.1, count: 1600), sampleRate: 16000, url: mix)
        // Read-only, so the committed write cannot remove its source.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: staging.path)
        addTeardownBlock {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: staging.path)
        }
        let recorder = MockRecorder()
        recorder.mixPath = mix
        let loop = WatchLoop(
            detector: FixedMeetingDetector(),
            recorderFactory: { recorder },
            pipelineQueue: queue,
            recordOnly: { true },
            recordOnlyDestination: { .unscoped(output) },
            notifier: notifier,
        )
        loop.permissionChecker = { .allHealthy }
        try await loop.startManualRecording(pid: getpid(), appName: "Teams", title: "Standup")
        return loop
    }

    func testAStopWhoseStagingFileStaysTellsTheUser() async throws {
        let notifier = RecordingNotifier()
        let queue = try makeIsolatedQueue()
        let loop = try await makeLoop(notifier: notifier, queue: queue)

        await loop.stopManualRecording()

        XCTAssertEqual(notifier.calls.map(\.title), ["Temporary Files Not Removed"])
        let body = try XCTUnwrap(notifier.calls.first?.body)
        XCTAssertTrue(body.contains("20260311_140000_mix.wav could not be removed from "), body)
        XCTAssertEqual(queue.processedLedger.load().map { URL(fileURLWithPath: $0).lastPathComponent }, ["20260311_140000_mix.wav"])
    }

    /// The folder also holds recordings that are still to be processed, so the
    /// files are named. In the App Store build it is in the app's container,
    /// where the home folder macOS gives the app is not the user's.
    func testTheTextSaysWhichFilesCanBeDeletedAndWhere() async throws {
        let notifier = RecordingNotifier()
        let loop = try await makeLoop(notifier: notifier)
        let home = try XCTUnwrap(getpwuid(getuid())).pointee.pw_dir.map { String(cString: $0) }
        let folder = try URL(fileURLWithPath: XCTUnwrap(home))
            .appendingPathComponent("Library/Containers/app/Data/Library/Application Support/MeetingTranscriber/recordings")
        let files = ["a_mix.wav", "a_app.wav"].map(folder.appendingPathComponent)

        loop.reportStagingFilesKept([files[0]])
        loop.reportStagingFilesKept(files)

        let shown = "~/Library/Containers/app/Data/Library/Application Support/MeetingTranscriber/recordings"
        XCTAssertEqual(notifier.calls.map(\.body), [
            "The recording was saved, but the temporary file a_mix.wav could not be removed from \(shown). "
                + "It is no longer needed and can be deleted.",
            "The recording was saved, but the temporary files a_mix.wav, a_app.wav could not be removed from \(shown). "
                + "They are no longer needed and can be deleted.",
        ])
    }

    func testAQuitWhoseStagingFileStaysTellsTheUser() async throws {
        let notifier = RecordingNotifier()
        let loop = try await makeLoop(notifier: notifier)

        await loop.finishForQuit()

        XCTAssertEqual(notifier.calls.map(\.title), ["Temporary Files Not Removed"])
    }
}
