#if !APPSTORE
    @testable import Automation
    import XCTest

    final class HookFileProblemTests: XCTestCase {
        private func script(_ dir: URL, mode: Int = 0o755) throws -> String {
            let path = try makeExecutableScript(in: dir, name: "hook-\(mode)", body: "exit 0")
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: path)
            return path
        }

        func testAProgramOfTheUserOrOfRootMayRun() throws {
            let dir = try makeTempDirectory(prefix: "hook_file")
            XCTAssertNil(try HookFileProblem.check(script(dir)))
            XCTAssertNil(try HookFileProblem.check(script(dir, mode: 0o700)))
            XCTAssertNil(HookFileProblem.check("/usr/bin/true"))
        }

        func testEachProblemIsFound() throws {
            let dir = try makeTempDirectory(prefix: "hook_file")
            XCTAssertEqual(HookFileProblem.check(dir.appendingPathComponent("none").path), .missing)
            XCTAssertEqual(HookFileProblem.check("usr/bin/true"), .missing)
            XCTAssertEqual(HookFileProblem.check(""), .missing)
            XCTAssertEqual(HookFileProblem.check(dir.path), .notAFile)
            XCTAssertEqual(HookFileProblem.check("/dev/null"), .notAFile)
            XCTAssertEqual(try HookFileProblem.check(script(dir, mode: 0o644)), .notExecutable)
            XCTAssertEqual(try HookFileProblem.check(script(dir, mode: 0o775)), .writableByOthers)
            XCTAssertEqual(try HookFileProblem.check(script(dir, mode: 0o757)), .writableByOthers)
            XCTAssertEqual(try HookFileProblem.check(script(dir), userID: getuid() + 1), .foreignOwner)
        }

        /// "Gone" only when it is: a folder the app may not enter, or a link
        /// that leads to itself, is something else to look for.
        func testAFileThatCannotBeLookedAtIsNotCalledMissing() throws {
            let dir = try makeTempDirectory(prefix: "hook_file")
            let path = try script(dir)
            XCTAssertEqual(HookFileProblem.check("\(path)/below"), .missing)
            let loop = dir.appendingPathComponent("loop").path
            try FileManager.default.createSymbolicLink(atPath: loop, withDestinationPath: loop)
            XCTAssertEqual(HookFileProblem.check(loop), .unreadable)

            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: dir.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path) }
            XCTAssertEqual(HookFileProblem.check(path), .unreadable)
        }

        /// A link counts as what it leads to, now and after it was changed.
        func testALinkIsFollowed() throws {
            let dir = try makeTempDirectory(prefix: "hook_file")
            let link = dir.appendingPathComponent("link")
            try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: script(dir))
            XCTAssertNil(HookFileProblem.check(link.path))

            try FileManager.default.removeItem(at: link)
            try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: script(dir, mode: 0o777))
            XCTAssertEqual(HookFileProblem.check(link.path), .writableByOthers)

            try FileManager.default.removeItem(at: link)
            try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "gone")
            XCTAssertEqual(HookFileProblem.check(link.path), .missing)
        }
    }
#endif
