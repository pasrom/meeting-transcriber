import AudioTapLib
@testable import Core
@testable import MeetingTranscriber
@testable import SpeechProcessing
import XCTest

/// Shared setup for the two suites that drive `ChannelHealthController` through
/// its `applyTick` seam: the tint episodes in `ChannelHealthIntegrationTests`
/// and the capture faults in `ChannelFaultIntegrationTests`. Split because one
/// class covering both grew past the file-length limit, and because the two
/// answer genuinely different questions about the same controller.
@MainActor
enum ChannelHealthHarness {
    /// A channel whose buffers stopped arriving: the tap died, the device was
    /// unplugged, the permission went away.
    static let stoppedDelivering = ChannelSignalAges(secondsSinceLastBuffer: 600, secondsSinceLastEnergy: 600)

    /// A channel still delivering buffers, every sample in them zero: muted by
    /// the device or by macOS, as opposed to merely quiet.
    static let deliveringSilence = ChannelSignalAges(secondsSinceLastBuffer: 0, secondsSinceLastEnergy: 600)
    /// Buffers arriving, and not one of them has ever carried a non-zero
    /// sample. `nil` is "never", which is what separates a tap that was never
    /// allowed to hear the app from one that worked and then died.
    static let silentSinceStart = ChannelSignalAges(secondsSinceLastBuffer: 0, secondsSinceLastEnergy: nil)

    /// A bare controller (not a full `AppState`), settings-backed closures and a
    /// notifier spy. The debounce is pinned to 30 s, the minimum the production
    /// clamp allows, and every test times relative to it.
    /// - Parameter test: the case the scratch suite's teardown is hung on.
    ///   This type is not an `XCTestCase`, so it has none of its own.
    static func make(
        for test: XCTestCase,
    ) -> (ChannelHealthController, MockRecorder, RecordingNotifier, AppSettings) {
        let suite = "ChannelHealthHarness-\(getpid())-\(UUID().uuidString)"
        test.addTeardownBlock { DefaultsSuite.remove(suite) }
        // swiftlint:disable:next force_unwrapping
        let defaults = DefaultsSuite.open(suite)!
        let settings = AppSettings(defaults: defaults)
        settings.perChannelIndicatorEnabled = true
        settings.asymmetricSilenceWarningSeconds = 30

        let notifier = RecordingNotifier()
        let controller = ChannelHealthController(
            notifier: notifier,
            debounceSeconds: { settings.asymmetricSilenceWarningSeconds },
            indicatorEnabled: { settings.perChannelIndicatorEnabled },
        )
        return (controller, MockRecorder(), notifier, settings)
    }
}
