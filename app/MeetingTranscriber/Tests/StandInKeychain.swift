@testable import Core
import Foundation
import os

/// A Keychain in memory, so that a test neither touches the user's nor leaves an
/// entry in it. It can keep a read or write waiting, as macOS does while it asks
/// the user, and refuse one, as after "Deny".
final class StandInKeychain: Sendable {
    private struct State {
        var entries: [String: String] = [:]
        var held: Set<String> = []
        var refusesReads = false
        var refusesWrites = false
        var calls: [Call] = []
        var waiting = 0
    }

    struct Call: Equatable {
        enum Kind { case read, exists, write }

        let kind: Kind
        let account: String
        let onMainThread: Bool
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let changed = NSCondition()

    var access: KeychainAccess {
        KeychainAccess(
            read: { [self] account in
                enter(.read, account)
                return state.withLock { state in
                    state.refusesReads ? .failed : state.entries[account].map(KeychainReading.found) ?? .missing
                }
            },
            exists: { [self] account in
                enter(.exists, account)
                return state.withLock { $0.entries[account] != nil }
            },
            write: { [self] account, value in
                enter(.write, account)
                return state.withLock { state in
                    guard !state.refusesWrites else { return false }
                    state.entries[account] = value.isEmpty ? nil : value
                    return true
                }
            },
        )
    }

    subscript(account: String) -> String? {
        get { state.withLock { $0.entries[account] } }
        set { state.withLock { $0.entries[account] = newValue } }
    }

    func refuse(reads: Bool = false, writes: Bool = false) {
        state.withLock { ($0.refusesReads, $0.refusesWrites) = (reads, writes) }
    }

    /// Calls for `account` block until `answer`.
    func ask(about account: String) {
        state.withLock { _ = $0.held.insert(account) }
    }

    func answer(about account: String) {
        changed.lock()
        state.withLock { _ = $0.held.remove(account) }
        changed.broadcast()
        changed.unlock()
    }

    var calls: [Call] {
        state.withLock(\.calls)
    }

    /// How many calls wait for an answer now.
    var waiting: Int {
        state.withLock(\.waiting)
    }

    func count(_ kind: Call.Kind, _ account: String) -> Int {
        calls.count { $0.kind == kind && $0.account == account }
    }

    /// A call on the main thread that waits would hang the test with it, so it
    /// gives up after a while and stays on record in `calls`.
    private func enter(_ kind: Call.Kind, _ account: String) {
        let call = Call(kind: kind, account: account, onMainThread: Thread.isMainThread)
        state.withLock { state in
            state.calls.append(call)
            state.waiting += 1
        }
        defer { state.withLock { $0.waiting -= 1 } }
        let deadline = Date().addingTimeInterval(call.onMainThread ? 1 : 60)
        changed.lock()
        while state.withLock({ $0.held.contains(account) }), changed.wait(until: deadline) {}
        changed.unlock()
    }
}
