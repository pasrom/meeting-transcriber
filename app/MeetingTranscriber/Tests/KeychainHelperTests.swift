@testable import Core
import Foundation
@testable import MeetingTranscriber
import XCTest

final class KeychainHelperTests: XCTestCase {
    private let testKey = "KEYCHAIN_TEST_\(UUID().uuidString)"

    /// Removes the item an earlier round-trip test left under a fixed name in the
    /// account's keychain, which both CI runners share. Remove once no runner
    /// can still hold one.
    override static func setUp() {
        super.setUp()
        KeychainHelper.delete(key: "HF_TOKEN_TEST")
    }

    override func tearDown() {
        KeychainHelper.delete(key: testKey)
        super.tearDown()
    }

    // MARK: - Save: add path (item doesn't exist)

    func testSaveAddsNewItem() {
        KeychainHelper.save(key: testKey, value: "secret123")
        XCTAssertEqual(KeychainHelper.read(key: testKey).value, "secret123")
    }

    // MARK: - Save: update path (item already exists)

    func testSaveUpdatesExistingItem() {
        KeychainHelper.save(key: testKey, value: "original")
        KeychainHelper.save(key: testKey, value: "updated")
        XCTAssertEqual(KeychainHelper.read(key: testKey).value, "updated")
    }

    // MARK: - Read non-existent key

    func testReadNonExistentReturnsNil() {
        XCTAssertEqual(KeychainHelper.read(key: "KEYCHAIN_NONEXISTENT_\(UUID().uuidString)"), .missing)
    }

    // MARK: - Exists

    func testExistsReturnsFalseForMissingKey() {
        XCTAssertFalse(KeychainHelper.exists(key: "KEYCHAIN_NONEXISTENT_\(UUID().uuidString)"))
    }

    func testExistsReturnsTrueAfterSave() {
        KeychainHelper.save(key: testKey, value: "value")
        XCTAssertTrue(KeychainHelper.exists(key: testKey))
    }

    // MARK: - Delete idempotency

    func testDeleteNonExistentKeyDoesNotCrash() {
        // Should be a no-op, not crash, and must leave every other item alone.
        KeychainHelper.save(key: testKey, value: "kept")
        KeychainHelper.delete(key: "KEYCHAIN_NONEXISTENT_\(UUID().uuidString)")
        XCTAssertEqual(KeychainHelper.read(key: testKey).value, "kept")
    }

    func testDoubleDeleteDoesNotCrash() {
        KeychainHelper.save(key: testKey, value: "toDelete")
        KeychainHelper.delete(key: testKey)
        KeychainHelper.delete(key: testKey)
        XCTAssertFalse(KeychainHelper.exists(key: testKey))
    }

    // MARK: - Delete clears read and exists

    func testDeleteClearsValue() {
        KeychainHelper.save(key: testKey, value: "temporary")
        XCTAssertTrue(KeychainHelper.exists(key: testKey))

        KeychainHelper.delete(key: testKey)
        XCTAssertEqual(KeychainHelper.read(key: testKey), .missing)
        XCTAssertFalse(KeychainHelper.exists(key: testKey))
    }
}
