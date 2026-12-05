@testable import AudioTapLib
import CoreAudio
import XCTest

final class SafeMicInputTests: XCTestCase {
    private func device(
        _ id: AudioDeviceID, _ uid: String, _ transport: UInt32,
        alive: Bool = true, input: Bool = true,
    ) -> SafeMicInput.Device {
        SafeMicInput.Device(id: id, uid: uid, transport: transport, isAlive: alive, hasInput: input)
    }

    func testPreferredBuiltInAndUSBWinOverOtherBuiltIns() {
        let builtIn = device(1, "built-in", kAudioDeviceTransportTypeBuiltIn)
        let otherBuiltIn = device(2, "other", kAudioDeviceTransportTypeBuiltIn)
        let usb = device(3, "usb", kAudioDeviceTransportTypeUSB)
        let devices = [builtIn, otherBuiltIn, usb]
        XCTAssertEqual(SafeMicInput.select(devices, preferredUID: "other")?.id, 2)
        XCTAssertEqual(SafeMicInput.select(devices, preferredUID: "usb")?.id, 3)
        XCTAssertTrue(SafeMicInput.isAllowed(usb, preferredUID: "usb"))
        XCTAssertFalse(SafeMicInput.isAllowed(usb, preferredUID: nil))
    }

    func testFallbackIsDeterministicBuiltInOnly() {
        let devices = [
            device(7, "z", kAudioDeviceTransportTypeBuiltIn),
            device(5, "a", kAudioDeviceTransportTypeBuiltIn),
            device(4, "a", kAudioDeviceTransportTypeBuiltIn),
            device(1, "usb", kAudioDeviceTransportTypeUSB),
        ]
        XCTAssertEqual(SafeMicInput.select(devices, preferredUID: nil)?.id, 4)
        XCTAssertEqual(SafeMicInput.select(devices.reversed().map(\.self), preferredUID: "missing")?.id, 4)
        XCTAssertNil(SafeMicInput.select([devices[3]], preferredUID: nil))
    }

    func testUnsafeTransportsNeverSelectedEvenWhenPreferred() {
        let transports: [UInt32] = [
            kAudioDeviceTransportTypeBluetooth,
            kAudioDeviceTransportTypeBluetoothLE,
            kAudioDeviceTransportTypeAggregate,
            kAudioDeviceTransportTypeVirtual,
            0,
            UInt32.max,
        ]
        for transport in transports {
            let unsafe = device(1, "preferred", transport)
            let builtIn = device(2, "built-in", kAudioDeviceTransportTypeBuiltIn)
            XCTAssertFalse(SafeMicInput.isAllowed(unsafe, preferredUID: "preferred"))
            XCTAssertEqual(SafeMicInput.select([unsafe, builtIn], preferredUID: "preferred")?.id, 2)
            XCTAssertNil(SafeMicInput.select([unsafe], preferredUID: "preferred"))
        }
    }

    func testStrictSelectionNeverSubstitutesBuiltInOrBluetooth() {
        let devices = [
            device(1, "built-in", kAudioDeviceTransportTypeBuiltIn),
            device(2, "bluetooth", kAudioDeviceTransportTypeBluetooth),
            device(3, "usb", kAudioDeviceTransportTypeUSB),
            device(4, "gone", kAudioDeviceTransportTypeUSB, alive: false),
        ]
        XCTAssertNil(SafeMicInput.selectExact(devices, uid: "missing"))
        XCTAssertNil(SafeMicInput.selectExact(devices, uid: "bluetooth"))
        XCTAssertNil(SafeMicInput.selectExact(devices, uid: "gone"))
        XCTAssertEqual(SafeMicInput.selectExact(devices, uid: "usb")?.id, 3)
    }

    func testDeadOutputOnlyAndUnidentifiedDevicesAreRejected() {
        let invalid = [
            device(1, "dead", kAudioDeviceTransportTypeBuiltIn, alive: false),
            device(2, "output", kAudioDeviceTransportTypeBuiltIn, input: false),
            device(3, "", kAudioDeviceTransportTypeBuiltIn),
            device(kAudioObjectUnknown, "unknown", kAudioDeviceTransportTypeBuiltIn),
            device(4, "usb", kAudioDeviceTransportTypeUSB, alive: false),
        ]
        for candidate in invalid {
            XCTAssertFalse(SafeMicInput.isAllowed(candidate, preferredUID: candidate.uid))
        }
        XCTAssertNil(SafeMicInput.select(invalid, preferredUID: "usb"))
    }
}
