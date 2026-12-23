import CoreAudio
import os

/// Property listeners whose late notifications are harmless by construction.
///
/// The HAL does not say when a removed listener is guaranteed not to fire any
/// more, so a listener whose client data points at an object can be called
/// with a pointer to a freed one. Here the client data is a number that is
/// never used twice: a notification looks it up, and one that comes after
/// `remove` finds nothing.
///
/// The function-pointer API rather than the block one, because removing needs
/// the very pointer that was registered, and Swift gives no control over when
/// a closure is wrapped into a new block.
final class MicInputListeners: Sendable {
    static let shared = MicInputListeners()

    private struct State {
        var lastID: UInt = 0
        var handlers: [UInt: @Sendable (AudioObjectPropertySelector) -> Void] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// The client data to register `listenerProc` with.
    func add(_ handler: @escaping @Sendable (AudioObjectPropertySelector) -> Void) -> UInt {
        state.withLock { state in
            state.lastID += 1
            state.handlers[state.lastID] = handler
            return state.lastID
        }
    }

    func remove(_ id: UInt) {
        state.withLock { $0.handlers[id] = nil }
    }

    func notify(_ id: UInt, _ selector: AudioObjectPropertySelector) {
        let handler = state.withLock { $0.handlers[id] }
        handler?(selector)
    }

    /// The one listener function, for every device and property.
    static let listenerProc: AudioObjectPropertyListenerProc = { _, count, addresses, clientData in
        let id = UInt(bitPattern: clientData)
        for index in 0 ..< Int(count) {
            shared.notify(id, addresses[index].mSelector)
        }
        return noErr
    }
}
