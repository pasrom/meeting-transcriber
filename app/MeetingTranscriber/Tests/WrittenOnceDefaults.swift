import Foundation
import os
import XCTest

/// The real suite `DefaultsSuite.open(_:)` hands out. It fails a test that reads
/// a key again after writing it a second time or removing it.
///
/// macOS can still return the earlier value then, which happened about once in
/// 90,000 rounds on a hosted CI runner. Such a test is green for weeks and then
/// red without a fault in the app. Here it is red the first time, and the
/// message names the way out: `InMemoryDefaults`.
///
/// Everything goes through to the real suite, so what the file, the domain or
/// another instance holds is what macOS makes of it. Each instance counts its
/// own writes, so a read through a second one is not noticed. That such a read
/// is right is an assumption: it was, in the one case that was measured.
///
/// Every typed read and write of `UserDefaults` ends in one of the three calls
/// below; `WrittenOnceDefaultsTests` holds that.
final class WrittenOnceDefaults: UserDefaults {
    private struct Writes {
        var last: [String: NSObject] = [:]
        var changed: Set<String> = []
    }

    /// The code under test may use the suite from any thread.
    private let writes = OSAllocatedUnfairLock(uncheckedState: Writes())
    private let suite: String

    override init?(suiteName: String?) {
        suite = suiteName.map { URL(fileURLWithPath: $0).lastPathComponent } ?? ""
        // Only `DefaultsSuite.open` makes one, with a path in the scratch folder.
        super.init(suiteName: suiteName) // swiftlint:disable:this scratch_defaults_suite
    }

    override func object(forKey defaultName: String) -> Any? {
        // Once per key: the first failure says it all.
        if writes.withLockUnchecked({ $0.changed.remove(defaultName) }) != nil {
            XCTFail("""
            "\(defaultName)" in "\(suite)" is read after it was written a second time or removed. A real suite can still \
            return the earlier value, so this test would fail by chance: give it `InMemoryDefaults()` \
            instead of `DefaultsSuite.open`.
            """)
        }
        return super.object(forKey: defaultName)
    }

    override func set(_ value: Any?, forKey defaultName: String) {
        note(value, forKey: defaultName)
        super.set(value, forKey: defaultName)
    }

    override func removeObject(forKey defaultName: String) {
        note(nil, forKey: defaultName)
        super.removeObject(forKey: defaultName)
    }

    /// Writing the same value again changes nothing a read could get wrong.
    private func note(_ value: Any?, forKey key: String) {
        let new = value.map { $0 as AnyObject } as? NSObject
        writes.withLockUnchecked { writes in
            if let last = writes.last[key], last != new { writes.changed.insert(key) }
            if let new { writes.last[key] = new }
        }
    }
}
