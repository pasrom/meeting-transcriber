@testable import Audio
import AudioTapLib
@testable import Core
@testable import MeetingTranscriber
@testable import SpeechProcessing
import ViewInspector
import XCTest

/// The switch behind the makeup gain for the built-in mic's raw array state
/// (issue #1090): on by default, persisted, and wired to its toggle. Whether
/// it reaches the capture is pinned where the capture configuration is built.
@MainActor
final class BuiltInMicBoostSettingTests: XCTestCase {
    private func freshSettings() -> AppSettings {
        let name = "built-in-mic-boost-\(UUID().uuidString)"
        let defaults = DefaultsSuite.open(name)!
        // swiftlint:disable:previous force_unwrapping
        addTeardownBlock { DefaultsSuite.remove(name) }
        return AppSettings(defaults: defaults)
    }

    /// On: unboosted, a real meeting's microphone track in that state was too
    /// quiet to transcribe at all.
    func testTheBoostIsOnByDefault() {
        XCTAssertTrue(freshSettings().boostQuietBuiltInMic)
    }

    func testTheChoicePersists() throws {
        let name = "built-in-mic-boost-persist-\(UUID().uuidString)"
        addTeardownBlock { DefaultsSuite.remove(name) }
        let defaults = try XCTUnwrap(DefaultsSuite.open(name))
        AppSettings(defaults: defaults).boostQuietBuiltInMic = false
        XCTAssertFalse(
            AppSettings(defaults: defaults).boostQuietBuiltInMic,
            "the choice has to survive a relaunch",
        )
    }

    func testToggleWritesBackToSettings() throws {
        let settings = freshSettings()
        let before = settings.boostQuietBuiltInMic
        let view = AudioSettingsView(settings: settings)
        let toggle = try view.inspect()
            .find(viewWithAccessibilityIdentifier: A11yID.boostQuietBuiltInMicToggle)
        try toggle.find(ViewType.Toggle.self).tap()
        XCTAssertEqual(settings.boostQuietBuiltInMic, !before)
    }

    // MARK: - From the setting to the capture configuration

    private struct NoCapture: Error {}

    /// The configuration a recorder opens its capture with. The capture
    /// itself is refused, so nothing is opened.
    private func configuration(of recorder: DualSourceRecorder, seen: ConfigurationBox) -> AudioCaptureConfiguration? {
        XCTAssertThrowsError(try recorder.start(source: .micOnly))
        return seen.value
    }

    private func makeRecorder() throws -> (DualSourceRecorder, ConfigurationBox) {
        let dir = try makeTempDirectory(prefix: "boost_recorder")
        let seen = ConfigurationBox()
        let recorder = DualSourceRecorder(recordingsDir: dir) { configuration in
            seen.value = configuration
            throw NoCapture()
        }
        return (recorder, seen)
    }

    /// Both values through the same path, so a constant fails one of them.
    func testTheRecorderHandsEitherChoiceToTheCapture() throws {
        for boost in [false, true] {
            let (recorder, seen) = try makeRecorder()
            recorder.boostQuietBuiltInMic = boost
            XCTAssertEqual(configuration(of: recorder, seen: seen)?.boostQuietBuiltInMic, boost)
        }
    }

    func testTheRecorderBoostsByDefault() throws {
        let (recorder, seen) = try makeRecorder()
        XCTAssertEqual(configuration(of: recorder, seen: seen)?.boostQuietBuiltInMic, true)
    }

    /// The recorder factory reads the setting into each recorder it builds,
    /// whatever the recorder held before.
    private func factoryCarries(_ boost: Bool) async throws {
        let dir = try makeTempDirectory(prefix: "boost_factory")
        let built = DualSourceRecorder(recordingsDir: dir)
        built.boostQuietBuiltInMic = !boost
        let controller = makeWatchingController(
            logDir: dir,
            // swiftlint:disable:next trailing_closure
            makeRecorder: { built },
        )
        controller.settings.boostQuietBuiltInMic = boost
        _ = await controller.makeRecorderFactory()()
        XCTAssertEqual(built.boostQuietBuiltInMic, boost)
    }

    func testTheRecorderFactoryCarriesTheSettingOn() async throws {
        try await factoryCarries(true)
    }

    func testTheRecorderFactoryCarriesTheSettingOff() async throws {
        try await factoryCarries(false)
    }

    // MARK: - From the settings to the remembered start gains

    /// The whole app side in one path: a gain the settings remember reaches
    /// the configuration of a recorder the factory built, and only with the
    /// boost on.
    private func configurationThroughTheFactory(boost: Bool) async throws -> AudioCaptureConfiguration? {
        let (built, seen) = try makeRecorder()
        let controller = try makeWatchingController(
            logDir: makeTempDirectory(prefix: "boost_gain_factory"),
            // swiftlint:disable:next trailing_closure
            makeRecorder: { built },
        )
        controller.settings.micRawArrayGainStore.remember(MicRawArraySettledGain(deviceUID: "built-in", gainDB: 45))
        controller.settings.boostQuietBuiltInMic = boost
        _ = await controller.makeRecorderFactory()()
        return configuration(of: built, seen: seen)
    }

    func testTheRememberedGainsReachTheCaptureWithTheBoostOn() async throws {
        let configuration = try await configurationThroughTheFactory(boost: true)
        XCTAssertEqual(try XCTUnwrap(configuration).micRawArrayStartGains, ["built-in": 45])
    }

    func testNoRememberedGainReachesTheCaptureWithTheBoostOff() async throws {
        let configuration = try await configurationThroughTheFactory(boost: false)
        XCTAssertEqual(try XCTUnwrap(configuration).micRawArrayStartGains, [:])
    }
}

@MainActor
private final class ConfigurationBox {
    var value: AudioCaptureConfiguration?
}
