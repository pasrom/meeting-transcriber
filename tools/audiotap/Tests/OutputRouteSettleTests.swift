@testable import AudioTapLib
import CoreAudio
import XCTest

/// When a Bluetooth output counts as settled (issue #693), on readings and
/// times a test hands in.
@available(macOS 14.2, *)
final class OutputRouteSettleTests: XCTestCase {
    private func headset(_ rate: Int, id: AudioObjectID = 7) -> OutputRouteReading {
        OutputRouteReading(deviceID: id, transport: kAudioDeviceTransportTypeBluetooth, nominalRate: rate, streamRate: rate)
    }

    /// Feeds the readings, each at its time, and returns the first verdict
    /// with the time it came at.
    private func settle(_ readings: [(at: TimeInterval, OutputRouteReading)]) -> (TimeInterval, OutputRouteSettle.Verdict)? {
        var rule = OutputRouteSettle()
        for (time, reading) in readings {
            if let verdict = rule.observe(reading, at: time) { return (time, verdict) }
        }
        return nil
    }

    /// The headset switches 0.4 s after the input opened. It is steady at its
    /// music rate until then, which must not pass for settled.
    func testTheSwitchIsWaitedForAndThenAShortSteadyStretch() throws {
        let readings = stride(from: 0, through: 40, by: 1).map { step -> (at: TimeInterval, OutputRouteReading) in
            (Double(step) * 0.05, headset(step < 8 ? 44100 : 16000))
        }

        let (time, verdict) = try XCTUnwrap(settle(readings))

        XCTAssertEqual(verdict, .settled)
        XCTAssertEqual(time, 0.6, accuracy: 0.001, "0.4 s to the switch, 0.2 s steady after it")
    }

    /// A call is already running on the headset: nothing is left to switch.
    func testAnOutputAlreadyInItsCallProfileCostsTheShortStretchOnly() {
        XCTAssertNil(settle([(0, headset(24000)), (0.15, headset(24000))])?.1)
        XCTAssertEqual(settle([(0, headset(24000)), (0.2, headset(24000))])?.1, .settled)
    }

    /// Such a device may play music at a rate that means a call elsewhere.
    func testALowRateOnBluetoothLEDoesNotCountAsACall() {
        var earbuds = headset(24000)
        earbuds.transport = kAudioDeviceTransportTypeBluetoothLE
        XCTAssertNil(settle([(0, earbuds), (1.95, earbuds)])?.1)
        XCTAssertEqual(settle([(0, earbuds), (2, earbuds)])?.1, .settled)
    }

    /// A headset that keeps its music rate cannot be told from one that has
    /// not begun to switch, until the slowest switch on record is over.
    func testAnOutputThatNeverSwitchesIsReleasedAfterTheQuietStretch() {
        XCTAssertNil(settle([(0, headset(48000)), (1.95, headset(48000))])?.1)
        XCTAssertEqual(settle([(0, headset(48000)), (2, headset(48000))])?.1, .settled)
    }

    /// Later than any switch on record: still waited for, and the bound leaves
    /// it time to settle.
    func testALateSwitchIsWaitedForToo() throws {
        let (time, verdict) = try XCTUnwrap(settle([
            (0, headset(44100)), (1.9, headset(44100)), (1.95, headset(16000)), (2.6, headset(24000)), (2.85, headset(24000)),
        ]))

        XCTAssertEqual(time, 2.85)
        XCTAssertEqual(verdict, .settled)
    }

    /// Back at the music rate after a first switch: not settled on the way.
    func testARateThatGoesBackStartsOver() {
        XCTAssertNil(settle([
            (0, headset(44100)), (0.3, headset(16000)), (0.45, headset(44100)), (0.9, headset(44100)), (1.5, headset(16000)),
            (1.65, headset(16000)),
        ])?.1)
    }

    /// The output moved to a device that has no profile to switch.
    func testAnOutputThatLeftBluetoothNeedsTheShortStretchOnly() {
        let speakers = OutputRouteReading(
            deviceID: 3, transport: kAudioDeviceTransportTypeBuiltIn, nominalRate: 48000, streamRate: 48000,
        )

        XCTAssertEqual(settle([(0, headset(44100)), (0.3, speakers), (0.5, speakers)])?.0, 0.5)
    }

    /// A device in the middle of a change may not answer. That is no rate to
    /// build on, however long it lasts, short of the bound.
    func testAnUnreadableOutputIsNeverSettled() {
        let gone = OutputRouteReading(deviceID: nil, transport: nil, nominalRate: 0, streamRate: 0)
        XCTAssertNil(settle([(0, gone), (2.9, gone)])?.1)
        XCTAssertNil(settle([(0, headset(0)), (2.9, headset(0))])?.1)
        XCTAssertEqual(settle([(0, gone), (3, gone)])?.1, .timedOut)
    }

    func testAnOutputThatKeepsChangingEndsAtTheBound() throws {
        let readings = stride(from: 0, through: 80, by: 1).map { step -> (at: TimeInterval, OutputRouteReading) in
            (Double(step) * 0.05, headset(step.isMultiple(of: 2) ? 16000 : 44100))
        }

        let (time, verdict) = try XCTUnwrap(settle(readings))

        XCTAssertEqual(verdict, .timedOut)
        XCTAssertEqual(time, 3, accuracy: 0.001)
    }

    /// Two rates of one device moving apart is a change like any other.
    func testAStreamFormatThatMovesAloneCountsAsAChange() {
        var late = headset(16000)
        late.streamRate = 24000
        XCTAssertNil(settle([(0, headset(16000)), (0.15, late), (0.3, late)])?.1)
    }

    func testOnlyBluetoothTransportsCount() {
        for (transport, expected) in [
            (kAudioDeviceTransportTypeBluetooth, true), (kAudioDeviceTransportTypeBluetoothLE, true),
            (kAudioDeviceTransportTypeBuiltIn, false), (kAudioDeviceTransportTypeUSB, false),
            (kAudioDeviceTransportTypeAggregate, false),
        ] {
            XCTAssertEqual(isBluetoothTransport(transport), expected, transportTypeName(transport))
        }
        XCTAssertFalse(isBluetoothTransport(nil))
    }
}
