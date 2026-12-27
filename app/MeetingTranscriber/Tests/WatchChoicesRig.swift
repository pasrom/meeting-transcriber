@testable import Core
@testable import Detection
@testable import MeetingTranscriber
@testable import Pipeline
import XCTest

/// The detectors production builds from the settings, over scratch settings
/// a test changes afterwards.
@MainActor
struct WatchChoicesRig {
    let settings: AppSettings
    let assertions: PowerAssertionDetector
    let mic: MicInputDetector

    var composite: CompositeMeetingDetector {
        CompositeMeetingDetector([assertions, mic])
    }

    static let customApp = "com.example.callapp"
    static let teamsCall = PowerAssertionFixture.teamsCall(1, 2)
    static let zoomCall = PowerAssertionFixture.assertions((20, "zoom.us", "zoom call"))
    static let chromeCall = PowerAssertionFixture.assertions((30, "Google Chrome", PowerAssertionFixture.webRTC))
}

/// Consent prompt that stays open until the test answers it.
final class OpenPrompt: AppNotifying {
    private var continuation: CheckedContinuation<ConsentAnswer, Never>?

    var isOpen: Bool {
        continuation != nil
    }

    func notify(title _: String, body _: String, urgency _: NotificationUrgency) {}

    @MainActor
    func askToRecord(title _: String, body _: String, offersNever _: Bool) async -> ConsentAnswer {
        await withCheckedContinuation { continuation = $0 }
    }

    func resolveBrowserConsent(granted: Bool) -> Bool {
        guard let continuation else { return false }
        self.continuation = nil
        continuation.resume(returning: granted ? .granted : .declined)
        return true
    }
}

@MainActor
extension XCTestCase {
    /// The production detectors over scratch settings, with nothing running.
    func makeWatchChoicesRig(_ configure: (AppSettings) -> Void = { _ in }) throws -> WatchChoicesRig {
        let suite = "WatchChoices-\(getpid())-\(UUID().uuidString)"
        addTeardownBlock { DefaultsSuite.remove(suite) }
        let settings = try AppSettings(defaults: XCTUnwrap(DefaultsSuite.open(suite)))
        configure(settings)
        let detectors = WatchingController.defaultDetectors(settings: settings)
        let assertions = try XCTUnwrap(detectors.compactMap { $0 as? PowerAssertionDetector }.first)
        let mic = try XCTUnwrap(detectors.compactMap { $0 as? MicInputDetector }.first)
        assertions.knownProcesses.reader = PowerAssertionFixture.reader { pid in
            .team(pid == 20 ? PowerAssertionFixture.zoom : PowerAssertionFixture.microsoft)
        }
        assertions.windowListProvider = { [] }
        assertions.assertionProvider = { [:] }
        mic.windowListProvider = { [] }
        mic.processProvider = { [] }
        mic.mainAppPIDProvider = { _ in nil }
        mic.responsibleAppProvider = { _ in MicInputDetector.ResponsibleApp(pid: 40, bundleID: "com.apple.Safari") }
        return WatchChoicesRig(settings: settings, assertions: assertions, mic: mic)
    }

    func holdingTheMic(_ bundleIDs: String...) -> () -> [MicInputDetector.AudioProcessSnapshot] {
        { bundleIDs.map { MicInputDetector.AudioProcessSnapshot(bundleID: $0, pid: 50, isRunningInput: true) } }
    }

    /// The meeting `detector` reports by its second poll, the default count.
    func confirm(_ detector: any MeetingDetecting) -> DetectedMeeting? {
        _ = detector.checkOnce()
        return detector.checkOnce()
    }
}
