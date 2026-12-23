@testable import AudioTapLib
import CoreAudio
import XCTest

/// A property listener that comes late reaches nobody.
final class MicInputListenersTests: XCTestCase {
    /// Call the registered function the way the HAL does.
    private func notify(_ id: UInt, _ selector: AudioObjectPropertySelector) {
        var address = AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain,
        )
        XCTAssertEqual(MicInputListeners.listenerProc(1, 1, &address, UnsafeMutableRawPointer(bitPattern: id)), noErr)
    }

    func testANotificationReachesItsOwnHandlerUntilThatIsRemoved() {
        let first = TestCounter()
        let second = TestCounter()
        let firstID = MicInputListeners.shared.add { _ in first.increment() }
        let secondID = MicInputListeners.shared.add { selector in
            if selector == kAudioDevicePropertyDeviceIsAlive { second.increment() }
        }

        notify(firstID, kAudioDevicePropertyNominalSampleRate)
        notify(secondID, kAudioDevicePropertyDeviceIsAlive)
        XCTAssertEqual([first.total, second.total], [1, 1])

        MicInputListeners.shared.remove(firstID)
        notify(firstID, kAudioDevicePropertyNominalSampleRate)
        XCTAssertEqual(first.total, 1, "the HAL may still call a listener that was removed")

        MicInputListeners.shared.remove(secondID)
        let third = TestCounter()
        let thirdID = MicInputListeners.shared.add { _ in third.increment() }
        notify(firstID, kAudioDevicePropertyNominalSampleRate)
        notify(secondID, kAudioDevicePropertyNominalSampleRate)
        XCTAssertEqual(third.total, 0, "a number is never used twice")
        MicInputListeners.shared.remove(thirdID)
    }
}
