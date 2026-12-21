@testable import Audio
import AudioTapLib
@testable import Core
@testable import MeetingTranscriber
@testable import SpeechProcessing
import XCTest

/// The raw-array boost's earned gain per input device, kept between
/// recordings (issue #1090): keyed by UID, always inside the controller's
/// range, and never poisoned by a value that is not a number.
final class MicRawArrayGainStoreTests: XCTestCase {
    private func freshDefaults() throws -> UserDefaults {
        let name = "mic-raw-array-gain-\(UUID().uuidString)"
        addTeardownBlock { DefaultsSuite.remove(name) }
        return try XCTUnwrap(DefaultsSuite.open(name))
    }

    private let range = AudioCaptureConfiguration.micRawArrayGainRangeDB

    func testNothingRememberedIsNoStartGain() throws {
        XCTAssertEqual(try MicRawArrayGainStore(defaults: freshDefaults()).startGains, [:])
    }

    /// The offset differs by machine and device, so one device's gain is never another's.
    func testAGainIsRememberedForItsDeviceOnly() throws {
        let defaults = try freshDefaults()
        let store = MicRawArrayGainStore(defaults: defaults)
        store.remember(MicRawArraySettledGain(deviceUID: "built-in", gainDB: 44))
        store.remember(MicRawArraySettledGain(deviceUID: "other", gainDB: 30))
        store.remember(MicRawArraySettledGain(deviceUID: "built-in", gainDB: 46))
        XCTAssertEqual(
            MicRawArrayGainStore(defaults: defaults).startGains, ["built-in": 46, "other": 30],
            "kept across instances, the later value of a device replacing the earlier one",
        )
    }

    func testAGainOutsideTheRangeIsClampedWhenWritten() throws {
        let store = try MicRawArrayGainStore(defaults: freshDefaults())
        store.remember(MicRawArraySettledGain(deviceUID: "high", gainDB: range.upperBound + 10))
        store.remember(MicRawArraySettledGain(deviceUID: "low", gainDB: range.lowerBound - 4))
        // What was written, not what the clamping reader makes of it.
        let written = try XCTUnwrap(store.defaults.dictionary(forKey: MicRawArrayGainStore.defaultsKey) as? [String: Double])
        XCTAssertEqual(written, ["high": Double(range.upperBound), "low": Double(range.lowerBound)])
    }

    func testANonFiniteGainIsNotWrittenAndTheEarlierOneStays() throws {
        let store = try MicRawArrayGainStore(defaults: freshDefaults())
        store.remember(MicRawArraySettledGain(deviceUID: "built-in", gainDB: 40))
        store.remember(MicRawArraySettledGain(deviceUID: "built-in", gainDB: .nan))
        store.remember(MicRawArraySettledGain(deviceUID: "built-in", gainDB: .infinity))
        XCTAssertEqual(store.startGains, ["built-in": 40])
    }

    /// Whatever is in the defaults (an older build, a hand edit), only a
    /// number inside the range comes back out.
    func testWhatIsReadBackIsClampedAndAnythingElseDropped() throws {
        let defaults = try freshDefaults()
        defaults.set(
            ["high": 80.0, "huge": 1e100, "low": -3.0, "fine": 41.5, "text": "loud", "nan": Double.nan],
            forKey: MicRawArrayGainStore.defaultsKey,
        )
        XCTAssertEqual(
            MicRawArrayGainStore(defaults: defaults).startGains,
            ["high": range.upperBound, "huge": range.upperBound, "low": range.lowerBound, "fine": 41.5],
        )
    }

    func testAValueOfTheWrongShapeIsNoGains() throws {
        let defaults = try freshDefaults()
        defaults.set("not a dictionary", forKey: MicRawArrayGainStore.defaultsKey)
        XCTAssertEqual(MicRawArrayGainStore(defaults: defaults).startGains, [:])
    }

    /// The settings hand out a store on their own defaults, so the gains are
    /// kept where every other setting is.
    @MainActor
    func testTheSettingsStoreKeepsItsGainsInTheSettingsDefaults() throws {
        let defaults = try freshDefaults()
        AppSettings(defaults: defaults).micRawArrayGainStore
            .remember(MicRawArraySettledGain(deviceUID: "built-in", gainDB: 43))
        XCTAssertEqual(MicRawArrayGainStore(defaults: defaults).startGains, ["built-in": 43])
    }
}
