@testable import Core
import Foundation
import os

/// A Keychain in memory, so that a test neither touches the user's nor leaves an
/// entry in it. It can keep a read or write waiting, as macOS does while it asks
/// the user, and refuse one, as after "Deny".
final class StandInKeychain: Sendable {
    private struct State {
        var entries: [String: String] = [:]
        var held: [String: Set<Call.Kind>] = [:]
        var holdsAll = false
        var refusesReads = false
        var refusesWrites = false
        var calls: [Call] = []
        var waiting = 0
    }

    struct Call: Equatable {
        enum Kind: CaseIterable { case read, exists, write }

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
        ask(about: account, for: Set(Call.Kind.allCases))
    }

    func ask(about account: String, for kinds: Set<Call.Kind>) {
        state.withLock { $0.held[account] = kinds }
    }

    /// The same for every account, as for one whose name the test cannot know.
    func askAboutEverything() {
        state.withLock { $0.holdsAll = true }
    }

    func answerEverything() {
        changed.lock()
        state.withLock { ($0.held, $0.holdsAll) = ([:], false) }
        changed.broadcast()
        changed.unlock()
    }

    func answer(about account: String) {
        changed.lock()
        state.withLock { $0.held[account] = nil }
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
        }
        let deadline = Date().addingTimeInterval(call.onMainThread ? 1 : 60)
        changed.lock()
        defer { changed.unlock() }
        guard isHeld(kind, account) else { return }
        state.withLock { $0.waiting += 1 }
        defer { state.withLock { $0.waiting -= 1 } }
        while isHeld(kind, account), changed.wait(until: deadline) {}
    }

    private func isHeld(_ kind: Call.Kind, _ account: String) -> Bool {
        state.withLock { $0.holdsAll || $0.held[account]?.contains(kind) == true }
    }
}
