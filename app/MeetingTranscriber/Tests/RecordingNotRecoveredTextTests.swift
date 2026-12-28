@testable import Core
@testable import MeetingTranscriber
import XCTest

@MainActor
final class RecordingNotRecoveredTextTests: XCTestCase {
    /// In the App Store build the folder is in the app's container, where the
    /// home folder macOS gives the app is not the user's.
    func testTheFolderIsShownFromTheHomeFolderOfTheAccount() throws {
        let notifier = RecordingNotifier()
        let controller = try PipelineController(
            settings: AppSettings(defaults: InMemoryDefaults()), notifier: notifier,
            queueEnvironment: IsolatedQueueEnvironment.make(logDir: makeTempDirectory(prefix: "not_recovered_text")),
        )
        let home = try XCTUnwrap(getpwuid(getuid())).pointee.pw_dir.map { String(cString: $0) }
        let folder = try URL(fileURLWithPath: XCTUnwrap(home))
            .appendingPathComponent("Library/Containers/app/Data/Library/Application Support/MeetingTranscriber/recordings")

        controller.reportNotRecovered(["20260311_140000"], in: folder)

        XCTAssertEqual(notifier.calls.map(\.body), [
            "The audio of 20260311_140000 is kept in "
                + "~/Library/Containers/app/Data/Library/Application Support/MeetingTranscriber/recordings, "
                + "but could not be put together. The disk may be full. The app tries again after its next launch.",
        ])
    }
}
