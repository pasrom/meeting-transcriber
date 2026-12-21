@testable import Audio
import AudioTapLib
@testable import Core
@testable import MeetingTranscriber
import XCTest

/// The recorder's part of the raw-array boost's remembered gain (issue #1090):
/// what it keeps at the stop, only with the boost on. What it hands the
/// capture at the start is pinned end to end in `BuiltInMicBoostSettingTests`.
@MainActor
final class DualSourceRecorderRawArrayGainTests: XCTestCase {
    private func gainStore() throws -> MicRawArrayGainStore {
        let name = "recorder-gain-\(UUID().uuidString)"
        addTeardownBlock { DefaultsSuite.remove(name) }
        return try MicRawArrayGainStore(defaults: XCTUnwrap(DefaultsSuite.open(name)))
    }

    /// A started recorder with 44 dB remembered for the built-in mic, its capture, and the store.
    private func makeRecorder(boost: Bool) throws -> (DualSourceRecorder, FakeCaptureSession, MicRawArrayGainStore) {
        let capture = FakeCaptureSession()
        let recorder = try DualSourceRecorder(recordingsDir: makeTempDirectory(prefix: "recorder_gain")) { _ in capture }
        let store = try gainStore()
        store.remember(MicRawArraySettledGain(deviceUID: "built-in", gainDB: 44))
        recorder.micRawArrayGainStore = store
        recorder.boostQuietBuiltInMic = boost
        try recorder.start(source: .micOnly)
        return (recorder, capture, store)
    }

    /// Kept at the stop whether or not the file work after it succeeds: this
    /// capture wrote no track, so the stop itself throws.
    func testTheGainARecordingEarnedIsRememberedAtItsStop() throws {
        let (recorder, capture, store) = try makeRecorder(boost: true)
        capture.micRawArraySettledGain = MicRawArraySettledGain(deviceUID: "built-in", gainDB: 41)
        _ = try? recorder.stop()
        XCTAssertEqual(store.startGains, ["built-in": 41])
    }

    func testARecordingThatEarnedNothingLeavesTheRememberedGain() throws {
        let (recorder, _, store) = try makeRecorder(boost: true)
        _ = try? recorder.stop()
        XCTAssertEqual(store.startGains, ["built-in": 44])
    }

    /// The capture reports nothing with the boost off; were it to, the
    /// recorder would still write nothing.
    func testWithTheBoostOffNothingIsRemembered() throws {
        let (recorder, capture, store) = try makeRecorder(boost: false)
        capture.micRawArraySettledGain = MicRawArraySettledGain(deviceUID: "built-in", gainDB: 41)
        _ = try? recorder.stop()
        XCTAssertEqual(store.startGains, ["built-in": 44])
    }
}
