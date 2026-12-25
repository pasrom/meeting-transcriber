@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline
@testable import SpeechProcessing
import ViewInspector
import XCTest

/// One choice over the two stored echo switches, whose keys and meaning stay.
@MainActor
final class EchoRemovalSettingTests: XCTestCase {
    /// What each pair of stored switches reads as. Both on is a state the two
    /// former switches allowed, and cancellation won.
    func testTheChoiceReadsTheStoredSwitches() throws {
        let settings = try makeIsolatedSettings()
        for (cancellation, dedup, choice) in [
            (false, false, EchoRemoval.off), (false, true, .transcript),
            (true, false, .microphoneAudio), (true, true, .microphoneAudio),
        ] {
            settings.echoCancellationEnabled = cancellation
            settings.echoDedupEnabled = dedup
            XCTAssertEqual(settings.echoRemoval, choice, "cancellation \(cancellation), dedup \(dedup)")
        }
    }

    func testEachChoiceReadsBackFromEveryState() throws {
        let settings = try makeIsolatedSettings()
        for cancellation in [false, true] {
            for dedup in [false, true] {
                for choice in EchoRemoval.allCases {
                    settings.echoCancellationEnabled = cancellation
                    settings.echoDedupEnabled = dedup
                    settings.echoRemoval = choice
                    XCTAssertEqual(settings.echoRemoval, choice, "from \(cancellation), \(dedup)")
                }
            }
        }
    }

    /// "Off" has to leave nothing on behind the choice.
    func testOffSwitchesBothOff() throws {
        let settings = try makeIsolatedSettings()
        settings.echoCancellationEnabled = true
        settings.echoDedupEnabled = true
        settings.echoRemoval = .off
        XCTAssertFalse(settings.echoCancellationEnabled)
        XCTAssertFalse(settings.echoDedupEnabled)
    }

    /// The transcript repair can remove the user's own words, so it must not
    /// run behind another choice, whatever was chosen before.
    func testAChoiceMeansTheSameWhateverWasChosenBefore() throws {
        let settings = try makeIsolatedSettings()
        for dedup in [false, true] {
            for (choice, cancels, dedups) in [
                (EchoRemoval.off, false, false), (.transcript, false, true), (.microphoneAudio, true, false),
            ] {
                settings.echoCancellationEnabled = dedup
                settings.echoDedupEnabled = dedup
                settings.echoRemoval = choice
                XCTAssertEqual(settings.echoCancellationEnabled, cancels, "\(choice)")
                XCTAssertEqual(settings.echoDedupEnabled, dedups, "\(choice)")
            }
        }
    }

    /// The queue is built once, when watching starts, and has to follow the
    /// choice from then on. With one switch copied and the other read live, a
    /// change from the audio to the transcript removed the echo from neither.
    func testAQueueBuiltBeforeFollowsTheChoice() throws {
        let controller = try makeIsolatedPipelineController()
        controller.activate { ParakeetEngine() }
        controller.settings.echoRemoval = .microphoneAudio
        let queue = try XCTUnwrap(controller.makeQueue())
        for (choice, cancels, dedups) in [
            (EchoRemoval.transcript, false, true), (.microphoneAudio, true, false), (.off, false, false),
        ] {
            controller.settings.echoRemoval = choice
            XCTAssertEqual(queue.echoCancellationEnabled, cancels, "\(choice)")
            XCTAssertEqual(queue.echoDedupEnabled, dedups, "\(choice)")
        }
    }

    func testThePickerWritesTheChoice() throws {
        let settings = try makeIsolatedSettings()
        let picker = try AudioSettingsView(settings: settings).inspect()
            .find(viewWithAccessibilityIdentifier: A11yID.echoRemovalPicker).find(ViewType.Picker.self)
        try picker.select(value: EchoRemoval.microphoneAudio)
        XCTAssertTrue(settings.echoCancellationEnabled)
        XCTAssertEqual(try picker.selectedValue(EchoRemoval.self), .microphoneAudio)
    }
}
