import os

/// A flag one thread sets and another reads.
final class TestFlag: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: false)

    var isSet: Bool {
        state.withLock { $0 }
    }

    func set() {
        state.withLock { $0 = true }
    }
}

/// Counts calls from any thread.
final class TestCounter: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: 0)

    var total: Int {
        state.withLock { $0 }
    }

    func increment() {
        state.withLock { $0 += 1 }
    }
}
