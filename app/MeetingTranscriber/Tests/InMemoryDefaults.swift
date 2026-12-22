import Foundation

/// `UserDefaults` for code that saves one dictionary, held in memory, so a
/// test reads back exactly what was written last. A real suite does not promise
/// that: right after a key was written again, a read has returned the previous
/// value (seen on a hosted CI runner). A test that needs to know a value gets
/// through real `UserDefaults` opens a `DefaultsSuite` instead.
///
/// Only the calls below stay in memory; override another one before relying
/// on it, since the rest would reach the test process's own defaults.
final class InMemoryDefaults: UserDefaults {
    private var values: [String: Any] = [:]

    /// When set, every read returns this instead of what was written last, as
    /// a stale read would.
    var staleRead: Any?

    override func set(_ value: Any?, forKey defaultName: String) {
        // Bridged as the real one does, so a `CGFloat` reads back as a number.
        values[defaultName] = value.map { $0 as AnyObject }
    }

    // swiftlint:disable:next discouraged_optional_collection
    override func dictionary(forKey defaultName: String) -> [String: Any]? {
        (staleRead ?? values[defaultName]) as? [String: Any]
    }
}
