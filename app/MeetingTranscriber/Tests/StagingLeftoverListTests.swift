@testable import Pipeline
import XCTest

/// The file behind the recordings a later move has to pick up.
final class StagingLeftoverListTests: XCTestCase {
    private var dir: URL! // swiftlint:disable:this implicitly_unwrapped_optional
    private let mix = URL(fileURLWithPath: "/staging/20261030_120000_mix.wav")

    override func setUpWithError() throws {
        try super.setUpWithError()
        dir = try makeTempDirectory(prefix: "staging_leftover_list")
    }

    override func tearDownWithError() throws {
        if let dir { try? FileManager.default.removeItem(at: dir) }
        try super.tearDownWithError()
    }

    /// It holds paths and meeting titles.
    func testItIsReadableByItsOwnerOnly() throws {
        list.replaceEntries(naming: [mix], with: leftover("standup"))

        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)
    }

    func testAnotherEntryForTheSameFileReplacesTheFirst() {
        list.replaceEntries(naming: [mix], with: leftover("standup"))
        list.replaceEntries(naming: [mix], with: leftover("planning"))
        XCTAssertEqual(list.load().map(\.stem), ["planning"])

        list.replaceEntries(naming: [mix])
        XCTAssertEqual(list.load(), [])
    }

    /// Damaged, or from a newer version: its recordings are still in staging.
    func testAFileThatIsNoListIsSetAsideBeforeTheNextWrite() throws {
        try Data("{damaged".utf8).write(to: file)

        XCTAssertEqual(list.load(), [])
        list.replaceEntries(naming: [mix])
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "{damaged", "nothing to write, so left alone")
        list.replaceEntries(naming: [mix], with: leftover("standup"))

        XCTAssertEqual(list.load().map(\.stem), ["standup"])
        let aside = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(StagingLeftoverList.filename + ".corrupt-") }
        XCTAssertEqual(try aside.map { try String(contentsOf: $0, encoding: .utf8) }, ["{damaged"])
    }

    private var list: StagingLeftoverList {
        StagingLeftoverList(logDir: dir)
    }

    private var file: URL {
        dir.appendingPathComponent(StagingLeftoverList.filename)
    }

    private func leftover(_ stem: String) -> StagingLeftover {
        StagingLeftover(stem: stem, mix: mix, app: nil, mic: nil)
    }
}
