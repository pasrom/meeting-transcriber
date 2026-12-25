@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline
@testable import SpeechProcessing
import XCTest

/// The stored switch behind echo cancellation; the control is in
/// `EchoRemovalSettingTests`.
@MainActor
final class EchoCancellationSettingTests: XCTestCase {
    private func freshSettings() -> AppSettings {
        let name = "echo-cancel-\(UUID().uuidString)"
        let defaults = DefaultsSuite.open(name)!
        // swiftlint:disable:previous force_unwrapping
        addTeardownBlock { DefaultsSuite.remove(name) }
        return AppSettings(defaults: defaults)
    }

    /// Off by default, and it stays off until it has been watched working on
    /// real recordings rather than on an archive with synthetic loudspeaker
    /// echo. The measurement behind it says the trade is favourable; it does
    /// not say the model never fails, and it is known to remove nothing at all
    /// on a minority of recordings without reporting it.
    func testCancellationIsOffByDefault() {
        XCTAssertFalse(freshSettings().echoCancellationEnabled)
    }

    func testTogglePersists() throws {
        let name = "echo-cancel-persist-\(UUID().uuidString)"
        addTeardownBlock { DefaultsSuite.remove(name) }
        let defaults = try XCTUnwrap(DefaultsSuite.open(name))
        let settings = AppSettings(defaults: defaults)
        settings.echoCancellationEnabled = true
        XCTAssertTrue(
            AppSettings(defaults: defaults).echoCancellationEnabled,
            "the choice has to survive a relaunch",
        )
    }

    /// The queue is built once, when watching starts. Copied at construction,
    /// the setting could only take effect after stopping and restarting
    /// watching: the switch said yes and the next recording was processed by a
    /// queue still holding no, which is the shape of "the feature is on and
    /// does nothing" this project keeps having to undo.
    func testTheSettingReachesAQueueThatWasBuiltBeforeItChanged() {
        let settings = freshSettings()
        settings.echoCancellationEnabled = false
        // Bound to a local first: as a trailing argument the formatter
        // detaches it from the call.
        let live: () -> Bool = { settings.echoCancellationEnabled }
        let queue = PipelineQueue(
            logDir: FileManager.default.temporaryDirectory, echoCancellationEnabled: live,
        )
        XCTAssertFalse(queue.echoCancellationEnabled)

        settings.echoCancellationEnabled = true

        XCTAssertTrue(
            queue.echoCancellationEnabled,
            "turning it on must not wait for watching to be restarted",
        )
    }
}
