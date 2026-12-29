import Foundation
import os

/// One API key: which Keychain account it is under, and how to get at it
/// without waiting for the Keychain.
package struct StoredAPIKey: Sendable {
    let account: String
    let store: APIKeyStore

    package nonisolated(nonsending) func read() async -> KeychainReading {
        await store.read(account)
    }

    /// Without its contents, so macOS does not ask about another program's entry.
    package func exists() async -> Bool {
        await store.exists(account)
    }

    /// Saves the key, or deletes the entry when it is empty.
    package func save(_ key: String) {
        store.save(key, account)
    }

    /// Whether a save is still on its way to the Keychain.
    package var isSaving: Bool {
        store.isSaving(account)
    }

    /// Whether the last save failed. Known until the next one, so also to a field
    /// opened after that.
    package var hasFailedSave: Bool {
        store.hasFailedSave(account)
    }

    /// Waits for a save on its way, and says whether the last one worked.
    package nonisolated(nonsending) func lastSaveWorked() async -> Bool {
        await store.lastSaveWorked(account)
    }

    /// The key, empty when there is none or it cannot be read. Blocks the
    /// calling thread, for as long as macOS waits for an answer by the user.
    var blockingValue: String {
        store.readNow(account).value ?? ""
    }

    /// The same as the Keychain has it, after the saves on their way: for a use
    /// that must not begin with a key whose save then fails.
    var blockingSavedValue: String {
        store.readSaved(account).value ?? ""
    }
}

/// The Keychain for callers that must not wait for it: reads and saves run on
/// background threads, since macOS may ask the user first and the call returns
/// only once they answered.
///
/// A saved key counts from the moment it is handed over: until it is written,
/// every read here gives it instead of the old entry.
final class APIKeyStore: Sendable {
    private struct Reading {
        let id: Int
        var waiting: [CheckedContinuation<KeychainReading, Never>]
    }

    private struct Save {
        let id: Int
        let key: KeychainReading
        var waiting: [CheckedContinuation<Bool, Never>]
    }

    private struct State {
        var lastID = 0
        /// Both under way only: a key does not stay in memory for later readers.
        var readings: [String: Reading] = [:]
        var saves: [String: Save] = [:]
        var failedSaves: Set<String> = []
        /// One serial queue per account: of two saves the later one is what stays,
        /// and one that has to wait, as while macOS asks, holds up no other here.
        var queues: [String: DispatchQueue] = [:]
        var quitDeadline: DispatchTime?

        mutating func nextID() -> Int {
            lastID += 1
            return lastID
        }
    }

    private static let logger = Logger(subsystem: AppPaths.logSubsystem, category: "APIKeyStore")
    private let keychain: KeychainAccess
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let writes = DispatchGroup()
    private let quitBudget: TimeInterval

    init(keychain: KeychainAccess, quitBudget: TimeInterval = 5) {
        self.keychain = keychain
        self.quitBudget = quitBudget
    }

    /// Blocks the calling thread.
    func readNow(_ account: String) -> KeychainReading {
        handedOver(account) ?? keychain.read(account)
    }

    /// Blocks the calling thread, also for the saves handed over so far.
    func readSaved(_ account: String) -> KeychainReading {
        state.withLock { $0.queues[account] }?.sync {}
        return keychain.read(account)
    }

    /// Callers that ask while the account is being read here share that read, and
    /// the one question macOS may have about it. A save meanwhile answers them all.
    nonisolated(nonsending) func read(_ account: String) async -> KeychainReading {
        await withCheckedContinuation { continuation in
            let handedOver = state.withLock { state -> KeychainReading? in
                if let save = state.saves[account] { return save.key }
                if state.readings[account] == nil { startReading(account, &state) }
                state.readings[account]?.waiting.append(continuation)
                return nil
            }
            if let handedOver { continuation.resume(returning: handedOver) }
        }
    }

    func exists(_ account: String) async -> Bool {
        if let handedOver = handedOver(account) { return handedOver != .missing }
        return await withCheckedContinuation { continuation in
            Self.inBackground { [keychain] in continuation.resume(returning: keychain.exists(account)) }
        }
    }

    func save(_ key: String, _ account: String) {
        let known: KeychainReading = key.isEmpty ? .missing : .found(key)
        let readers = state.withLock { state in
            let id = state.nextID()
            // Who waits for an earlier save wants to know about the last one.
            state.saves[account] = Save(id: id, key: known, waiting: state.saves[account]?.waiting ?? [])
            state.failedSaves.remove(account)
            let queue = state.queues[account]
                ?? DispatchQueue(label: "\(AppPaths.logSubsystem).keychain-writes", qos: .userInitiated)
            state.queues[account] = queue
            queue.async(group: writes) { [self] in finishSave(id, account, worked: keychain.write(account, key)) }
            return state.readings.removeValue(forKey: account)?.waiting ?? []
        }
        readers.forEach { $0.resume(returning: known) }
    }

    func isSaving(_ account: String) -> Bool {
        handedOver(account) != nil
    }

    func hasFailedSave(_ account: String) -> Bool {
        state.withLock { $0.failedSaves.contains(account) }
    }

    nonisolated(nonsending) func lastSaveWorked(_ account: String) async -> Bool {
        await withCheckedContinuation { continuation in
            let (isSaving, hasFailed) = state.withLock { state in
                state.saves[account]?.waiting.append(continuation)
                return (state.saves[account] != nil, state.failedSaves.contains(account))
            }
            if !isSaving { continuation.resume(returning: !hasFailed) }
        }
    }

    /// Waits for the saves handed over so far.
    func finishSaves() {
        writes.wait()
    }

    /// The same for a quit, which asks more than once: the first time starts the
    /// one budget for all of them. `reserve` is what this time leaves of it.
    func finishSavesBeforeQuit(reserve: TimeInterval) {
        let deadline = state.withLock { state in
            let deadline = state.quitDeadline ?? .now() + quitBudget
            state.quitDeadline = deadline
            return deadline
        }
        if writes.wait(timeout: deadline - reserve) == .timedOut {
            Self.logger.error("Gave up waiting for an API key to be saved")
        }
    }

    private func handedOver(_ account: String) -> KeychainReading? {
        state.withLock { $0.saves[account]?.key }
    }

    private func finishSave(_ id: Int, _ account: String, worked: Bool) {
        let waiting = state.withLock { state -> [CheckedContinuation<Bool, Never>] in
            // Not when a later save took its place.
            guard let save = state.saves[account], save.id == id else { return [] }
            state.saves[account] = nil
            if !worked { state.failedSaves.insert(account) }
            return save.waiting
        }
        waiting.forEach { $0.resume(returning: worked) }
    }

    private func startReading(_ account: String, _ state: inout State) {
        let id = state.nextID()
        state.readings[account] = Reading(id: id, waiting: [])
        Self.inBackground { [self] in
            let result = keychain.read(account)
            let waiting = self.state.withLock { state -> [CheckedContinuation<KeychainReading, Never>] in
                // Not when a save answered them, and perhaps another read began.
                guard let reading = state.readings[account], reading.id == id else { return [] }
                state.readings[account] = nil
                return reading.waiting
            }
            waiting.forEach { $0.resume(returning: result) }
        }
    }

    /// Not in the task pool, whose few threads a question by macOS could hold up.
    private static func inBackground(_ work: @escaping @Sendable () -> Void) {
        DispatchQueue.global(qos: .userInitiated).async(execute: work)
    }
}
