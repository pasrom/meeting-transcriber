import Foundation
import os.log
import Security

/// What came of reading an entry. A read that failed (the user denied it, the
/// keychain stayed locked) is no answer to whether there is an entry.
package enum KeychainReading: Equatable, Sendable {
    case found(String)
    case missing
    case failed

    package var value: String? {
        if case let .found(value) = self { value } else { nil }
    }
}

/// The Keychain as `AppSettings` uses it, by account name. Every call blocks its
/// thread, for as long as a question by macOS stays unanswered.
package struct KeychainAccess: Sendable {
    let read: @Sendable (String) -> KeychainReading
    let exists: @Sendable (String) -> Bool
    /// Saves the value, or deletes the entry when it is empty. False when that failed.
    let write: @Sendable (_ account: String, _ value: String) -> Bool

    package static let live = Self(
        read: { KeychainHelper.read(key: $0) },
        exists: { KeychainHelper.exists(key: $0) },
        write: { $1.isEmpty ? KeychainHelper.delete(key: $0) : KeychainHelper.save(key: $0, value: $1) },
    )
}

/// macOS Keychain-based secret storage using Security.framework.
enum KeychainHelper {
    private static let service = AppPaths.logSubsystem
    private static let logger = Logger(subsystem: AppPaths.logSubsystem, category: "KeychainHelper")

    private static func baseQuery(for key: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
    }

    /// Store or update a value in the Keychain. Returns whether it is stored.
    @discardableResult
    static func save(key: String, value: String) -> Bool {
        guard let data = value.data(using: .utf8) else { return false }
        var query = baseQuery(for: key)
        query[kSecValueData as String] = data

        let addStatus = SecItemAdd(query as CFDictionary, nil)
        if addStatus == errSecDuplicateItem {
            let update = [kSecValueData as String: data]
            let updateStatus = SecItemUpdate(baseQuery(for: key) as CFDictionary, update as CFDictionary)
            if updateStatus != errSecSuccess {
                logger.error("Failed to update \(key): \(updateStatus)")
            }
            return updateStatus == errSecSuccess
        }
        if addStatus != errSecSuccess {
            logger.error("Failed to save \(key): \(addStatus)")
        }
        return addStatus == errSecSuccess
    }

    /// Read a value from the Keychain.
    static func read(key: String) -> KeychainReading {
        var query = baseQuery(for: key)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return .missing }
        guard status == errSecSuccess, let data = result as? Data, let value = String(data: data, encoding: .utf8) else {
            logger.error("Failed to read \(key): \(status)")
            return .failed
        }
        return .found(value)
    }

    /// Delete a value from the Keychain. Returns whether it is gone.
    @discardableResult
    static func delete(key: String) -> Bool {
        let status = SecItemDelete(baseQuery(for: key) as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    /// Check whether a value exists in the Keychain.
    static func exists(key: String) -> Bool {
        var query = baseQuery(for: key)
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        return SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
    }
}
