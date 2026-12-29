import Foundation
import os

/// `UserDefaults` held in memory, so a test reads back exactly what was
/// written last. A real suite does not promise that: after a key was written
/// again, a read has returned the previous value. Seen twice on hosted CI
/// runners in ways that show for how long: at least 245 ms in a plain program
/// written to measure it, and more than five seconds in a test that waited.
///
/// A test that needs to know a value gets through real `UserDefaults` opens a
/// `DefaultsSuite` instead, which fails it for such a read (`WrittenOnceDefaults`).
///
/// Only the calls below stay in memory; override another one before relying
/// on it, since the rest would reach the test process's own defaults. Typed
/// reads do not convert a value of another type as the real ones do (the
/// string "1", or 2.5 read as an integer); a test of that needs a
/// `DefaultsSuite` too.
class InMemoryDefaults: UserDefaults {
    /// Locked, because the code under test may use the settings from any thread,
    /// as it may the real ones.
    private let values = OSAllocatedUnfairLock(uncheckedState: [String: Any]())

    /// When set, every read returns this instead of what was written last, as
    /// a stale read would. Not locked: set it on the thread that reads.
    var staleRead: Any?

    override func object(forKey defaultName: String) -> Any? {
        staleRead ?? values.withLockUnchecked { $0[defaultName] }
    }

    override func set(_ value: Any?, forKey defaultName: String) {
        // Bridged as the real one does, so a `CGFloat` reads back as a number.
        values.withLockUnchecked { $0[defaultName] = value.map { $0 as AnyObject } }
    }

    override func removeObject(forKey defaultName: String) {
        values.withLockUnchecked { $0[defaultName] = nil }
    }

    /// All that is stored, as `persistentDomain(forName:)` gives it for a real suite.
    var stored: [String: Any] {
        values.withLockUnchecked { $0 }
    }

    // MARK: - Typed calls, all through the three above

    override func set(_ value: Bool, forKey defaultName: String) {
        set(value as Any?, forKey: defaultName)
    }

    override func set(_ value: Int, forKey defaultName: String) {
        set(value as Any?, forKey: defaultName)
    }

    override func set(_ value: Float, forKey defaultName: String) {
        set(value as Any?, forKey: defaultName)
    }

    override func set(_ value: Double, forKey defaultName: String) {
        set(value as Any?, forKey: defaultName)
    }

    override func bool(forKey defaultName: String) -> Bool {
        object(forKey: defaultName) as? Bool ?? false
    }

    override func integer(forKey defaultName: String) -> Int {
        object(forKey: defaultName) as? Int ?? 0
    }

    override func double(forKey defaultName: String) -> Double {
        object(forKey: defaultName) as? Double ?? 0
    }

    override func string(forKey defaultName: String) -> String? {
        object(forKey: defaultName) as? String
    }

    override func data(forKey defaultName: String) -> Data? {
        object(forKey: defaultName) as? Data
    }

    // swiftlint:disable discouraged_optional_collection
    override func array(forKey defaultName: String) -> [Any]? {
        object(forKey: defaultName) as? [Any]
    }

    override func stringArray(forKey defaultName: String) -> [String]? {
        object(forKey: defaultName) as? [String]
    }

    override func dictionary(forKey defaultName: String) -> [String: Any]? {
        object(forKey: defaultName) as? [String: Any]
    }
    // swiftlint:enable discouraged_optional_collection
}
