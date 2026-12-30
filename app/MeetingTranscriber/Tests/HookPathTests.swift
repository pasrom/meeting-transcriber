#if !APPSTORE
    @testable import Core
    import XCTest

    final class HookPathTests: XCTestCase {
        func testTheNameIsTheLastPart() {
            for (path, name) in [("/a/b", "b"), ("/a/b/", "b"), ("/a//b c.sh", "b c.sh"), ("/", "/"), ("", "")] {
                XCTAssertEqual(HookPath.name(of: path), name, path)
                XCTAssertEqual(HookConfiguration(path: path, isEnabled: true, events: []).name, name, path)
            }
        }

        /// To `Character` the accent belongs to the slash before it.
        func testAnAccentAtTheBeginningOfANameDoesNotBringTheFolderBefore() {
            XCTAssertEqual(HookPath.name(of: "/Private/\u{301}a").unicodeScalars.map(\.value), [0x301, 0x61])
            let settings = BuiltInHookSettings.obsidian(folder: "/Private//\u{301}a/")
            XCTAssertTrue(settings.isInSameFolder(as: .copyNotes(folder: "/Private/\u{301}a", transcript: false)))
            XCTAssertNotNil(BuiltInHookSettings.obsidian(folder: "/Private/x/../\u{301}a").problem)
        }
    }
#endif
