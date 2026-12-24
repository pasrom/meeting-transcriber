@testable import AudioTapLib
import CoreAudio
import XCTest

/// The listener for the system default input, down to the CoreAudio calls.
@MainActor
final class DefaultInputListenerRegistrarTests: XCTestCase {
    /// CoreAudio finds a listener to remove by function and client data, so
    /// both have to be those it was registered with. A block does not manage
    /// that from Swift: it stayed registered, one more with every recording.
    func testTheRemovalNamesTheListenerThatWasRegistered() throws {
        let registered = RegisteredListeners()
        let changes = TestCounter()
        let changed: @Sendable () -> Void = { changes.increment() }
        let adding: DefaultInputListenerRegistrar.HALCall = { _, proc, data in registered.add(proc, data) }
        let removing: DefaultInputListenerRegistrar.HALCall = { _, proc, data in registered.remove(proc, data) }
        let remove = try XCTUnwrap(
            DefaultInputListenerRegistrar.register(changed, for: kAudioHardwarePropertyDevices, adding: adding, removing: removing),
        )
        XCTAssertEqual(registered.count, 1)
        registered.notifyEverRegistered()
        settleEvents()
        XCTAssertEqual(changes.total, 1)

        remove()
        XCTAssertEqual(registered.count, 0)
        registered.notifyEverRegistered()
        settleEvents()
        XCTAssertEqual(changes.total, 1, "one that comes after the removal reaches nobody")
    }

    func testARefusedListenerIsNotKept() {
        let refusing: DefaultInputListenerRegistrar.HALCall = { _, _, _ in kAudioHardwareUnspecifiedError }
        let nothing: @Sendable () -> Void = {}
        XCTAssertNil(DefaultInputListenerRegistrar.register(nothing, for: kAudioHardwarePropertyDevices, adding: refusing))
    }
}

/// What CoreAudio keeps: function and client data, compared at the removal.
private final class RegisteredListeners: @unchecked Sendable {
    private struct Entry: Equatable {
        let function: UnsafeRawPointer
        let clientData: UnsafeMutableRawPointer?
    }

    private var entries: [Entry] = []
    private var ever: [(AudioObjectPropertyListenerProc, UnsafeMutableRawPointer?)] = []
    var count: Int {
        entries.count
    }

    private func entry(_ proc: AudioObjectPropertyListenerProc, _ data: UnsafeMutableRawPointer?) -> Entry {
        Entry(function: unsafeBitCast(proc, to: UnsafeRawPointer.self), clientData: data)
    }

    func add(_ proc: @escaping AudioObjectPropertyListenerProc, _ data: UnsafeMutableRawPointer?) -> OSStatus {
        entries.append(entry(proc, data))
        ever.append((proc, data))
        return noErr
    }

    func remove(_ proc: AudioObjectPropertyListenerProc, _ data: UnsafeMutableRawPointer?) -> OSStatus {
        entries.removeAll { $0 == entry(proc, data) }
        return noErr
    }

    func notifyEverRegistered() {
        var address = AudioObjectPropertyAddress()
        for (proc, data) in ever {
            _ = proc(1, 1, &address, data)
        }
    }
}
