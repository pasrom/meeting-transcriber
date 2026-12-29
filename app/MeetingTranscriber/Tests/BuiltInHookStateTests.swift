#if !APPSTORE
    @testable import Automation
    import XCTest

    /// Removing what a ready-made hook remembers, in a home folder of the test's own.
    final class BuiltInHookStateTests: XCTestCase {
        private let instance = UUID()

        private func makeHome() throws -> (home: URL, state: URL) {
            let home = try makeTempDirectory(prefix: "hook_state").withoutLinks
            let state = home.appendingPathComponent(".local/state/meeting-transcriber-hooks", isDirectory: true)
            try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
            return (home, state)
        }

        private func makeFolder(_ name: String, in parent: URL) throws -> URL {
            let folder = parent.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data().write(to: folder.appendingPathComponent("done"))
            return folder
        }

        private func names(in folder: URL) throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        }

        func testOnlyTheFolderOfTheInstanceIsRemoved() throws {
            let (home, state) = try makeHome()
            _ = try makeFolder("webhook-\(instance.uuidString)", in: state)
            let others = ["webhook", "webhook-\(UUID().uuidString)", "backup-\(instance.uuidString)", "old.webhook-\(instance.uuidString)"].sorted()
            for name in others {
                _ = try makeFolder(name, in: state)
            }
            _ = try makeFolder("webhook-\(instance.uuidString)", in: home)

            BuiltInHookState.remove(instance, home: home.path)

            XCTAssertEqual(try names(in: state), others)
            XCTAssertTrue(try names(in: home).contains("webhook-\(instance.uuidString)"), "removed outside the hooks' folder")
        }

        func testNoLinkIsFollowed() throws {
            let elsewhere = try makeTempDirectory(prefix: "hook_state_elsewhere").withoutLinks
            let target = try makeFolder("target", in: elsewhere)

            // In the place of the folder, and inside it.
            let (home, state) = try makeHome()
            let link = state.appendingPathComponent("webhook-\(instance.uuidString)")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
            let real = try makeFolder("obsidian-\(instance.uuidString)", in: state)
            try FileManager.default.createSymbolicLink(at: real.appendingPathComponent("inside"), withDestinationURL: target)
            BuiltInHookState.remove(instance, home: home.path)
            XCTAssertEqual(try names(in: state), ["webhook-\(instance.uuidString)"])
            XCTAssertEqual(try names(in: target), ["done"])

            // On the way to it.
            for part in [".local", ".local/state", ".local/state/meeting-transcriber-hooks"] {
                let (home, _) = try makeHome()
                let place = home.appendingPathComponent(part)
                let moved = elsewhere.appendingPathComponent(UUID().uuidString)
                try FileManager.default.moveItem(at: place, to: moved)
                try FileManager.default.createSymbolicLink(at: place, withDestinationURL: moved)
                let state = home.appendingPathComponent(".local/state/meeting-transcriber-hooks")
                _ = try makeFolder("webhook-\(instance.uuidString)", in: state)

                BuiltInHookState.remove(instance, home: home.path)

                XCTAssertEqual(try names(in: state), ["webhook-\(instance.uuidString)"], part)
            }
        }
    }
#endif
