@testable import MeetingTranscriber
@testable import Pipeline
import XCTest

/// A saved queue this version cannot read in full: a job a newer version saved
/// before a downgrade, a damaged entry, a file that is not a job list at all.
/// Nothing of it may be lost, whoever saves next.
final class PipelineSnapshotUnreadableTests: XCTestCase {
    private var dir: URL! // swiftlint:disable:this implicitly_unwrapped_optional
    private let fromNewerVersion = """
    {"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","meetingTitle":"Budget","appName":"Zoom","micDelay":0.1,
     "participants":["Speaker A"],"enqueuedAt":0.5,"state":"summarizing","warnings":[],
     "mixPath":"file:///rec/budget%20mix.wav","later":{"parts":["file:///rec/part.wav",7]}}
    """
    private let readable = """
    {"id":"11111111-8B86-D011-B42D-00C04FC964FF","meetingTitle":"Sync","appName":"Zoom","micDelay":0,
     "participants":[],"enqueuedAt":0,"state":"waiting","warnings":[]}
    """

    override func setUpWithError() throws {
        try super.setUpWithError()
        dir = try makeTempDirectory(prefix: "pipeline-snapshot-unreadable")
    }

    override func tearDownWithError() throws {
        if let dir { try? FileManager.default.removeItem(at: dir) }
        try super.tearDownWithError()
    }

    func testTheOtherJobsAreLoaded() throws {
        try write("[\(fromNewerVersion),null,\(readable),7]")

        XCTAssertEqual(try PipelineSnapshot.load(from: dir)?.map(\.meetingTitle), ["Sync"])
    }

    /// The version that knows the value finds the job as it saved it.
    func testAnUnreadableJobStaysInTheFileAcrossSaves() throws {
        try write("[\(fromNewerVersion),\(readable)]")
        let saved = try sorted(object(fromNewerVersion))

        try PipelineSnapshot.save([job("First")], to: dir)
        try PipelineSnapshot.save([job("Second")], to: dir)

        let entries = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [Any]).map(sorted)
        XCTAssertEqual(entries.count, 2)
        XCTAssertTrue(entries.contains(saved), "\(entries)")
        XCTAssertEqual(try PipelineSnapshot.load(from: dir)?.map(\.meetingTitle), ["Second"])
    }

    func testTheFileIsCopiedOnceBeforeItIsReplaced() throws {
        let original = "[\(fromNewerVersion),null,\(readable)]"
        try write(original)

        try PipelineSnapshot.save([job("First")], to: dir)
        try PipelineSnapshot.save([], to: dir)

        XCTAssertEqual(try copies(), [original])
    }

    /// Damage that comes on top of what was already set aside.
    func testFurtherDamageGetsItsOwnCopy() throws {
        try write("[\(fromNewerVersion)]")
        try PipelineSnapshot.save([], to: dir)
        let other = fromNewerVersion.replacingOccurrences(of: "Budget", with: "Planning")
        try write("[\(fromNewerVersion),\(other)]")

        try PipelineSnapshot.save([], to: dir)

        XCTAssertEqual(try copies().count, 2)
    }

    func testAFileThatIsNoJobListIsCopiedBeforeItIsReplaced() throws {
        try write("{{not valid json")

        try PipelineSnapshot.save([job("New")], to: dir)

        XCTAssertEqual(try copies(), ["{{not valid json"])
        XCTAssertEqual(try PipelineSnapshot.load(from: dir)?.map(\.meetingTitle), ["New"])
    }

    /// A number JSON can spell and no type can hold damages its own entry only.
    func testANumberNothingCanHoldCostsOnlyItsJob() throws {
        let original = "[\(readable.replacingOccurrences(of: "\"micDelay\":0", with: "\"micDelay\":1e999")),\(readable)]"
        try write(original)

        XCTAssertEqual(try PipelineSnapshot.load(from: dir)?.count, 1)
        try PipelineSnapshot.save([], to: dir)

        XCTAssertEqual(try copies(), [original])
    }

    /// The whole file is then refused as raw JSON, so none of its unreadable
    /// jobs can be carried over: the copy is what keeps them.
    func testUnreadableJobsBesideSuchANumberAreKeptInTheCopy() throws {
        let other = fromNewerVersion.replacingOccurrences(of: "Budget", with: "Planning")
        let damaged = readable.replacingOccurrences(of: "\"micDelay\":0", with: "\"micDelay\":1e999")
        let original = "[\(fromNewerVersion),\(damaged),\(other),\(readable)]"
        try write(original)

        XCTAssertEqual(try PipelineSnapshot.setAsideIfUnreadable(in: dir)?.unreadableCount, 3)
        try PipelineSnapshot.save([job("Sync")], to: dir)

        XCTAssertEqual(try copies(), [original])
        XCTAssertEqual(try PipelineSnapshot.load(from: dir)?.map(\.meetingTitle), ["Sync"])
    }

    /// Titles, participants and paths. The first save after an update meets a
    /// file others could read, and a swap keeps the permissions of the old one.
    func testTheQueueAndItsCopyAreReadableByTheirOwnerOnly() throws {
        try write("[\(fromNewerVersion)]")
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)

        try PipelineSnapshot.save([], to: dir)

        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.count, 2, "test premise")
        for file in files {
            let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
            XCTAssertEqual(mode, 0o600, file.lastPathComponent)
        }
    }

    /// It may be intact, so it is not replaced. A folder stands in for a file
    /// that fails to open: the replacement would go through, while without
    /// read permission it fails by itself.
    func testWhatCannotBeOpenedIsNotReplaced() throws {
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        let inside = file.appendingPathComponent("inside")
        try Data().write(to: inside)

        XCTAssertThrowsError(try PipelineSnapshot.save([], to: dir))

        XCTAssertTrue(FileManager.default.fileExists(atPath: inside.path))
    }

    func testAReadableOrEmptyFileLeavesNoCopy() throws {
        for content in ["[\(readable)]", "[]", "", " \n"] {
            try write(content)
            try PipelineSnapshot.save([], to: dir)
            XCTAssertEqual(try copies(), [], content)
        }
    }

    func testTheFilesOfAnUnreadableJobAreKnown() throws {
        XCTAssertEqual(try PipelineSnapshot.filesOfUnreadableJobs(in: dir), [])
        try write("[\(fromNewerVersion),\(readable)]")

        XCTAssertEqual(
            try Set(PipelineSnapshot.filesOfUnreadableJobs(in: dir).map(\.path)), ["/rec/budget mix.wav", "/rec/part.wav"],
        )
    }

    // MARK: - Helpers

    private var file: URL {
        dir.appendingPathComponent(PipelineSnapshot.snapshotFilename)
    }

    private func write(_ content: String) throws {
        try Data(content.utf8).write(to: file)
    }

    private func object(_ json: String) throws -> Any {
        try JSONSerialization.jsonObject(with: Data(json.utf8))
    }

    private func sorted(_ value: Any) throws -> String {
        try String(bytes: JSONSerialization.data(withJSONObject: value, options: .sortedKeys), encoding: .utf8) ?? ""
    }

    private func job(_ title: String) -> PipelineJob {
        PipelineJob(meetingTitle: title, appName: "Zoom", mixPath: nil, appPath: nil, micPath: nil, micDelay: 0)
    }

    private func copies() throws -> [String] {
        try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("pipeline_queue.json.corrupt-") }
            .map { try String(contentsOf: $0, encoding: .utf8) }
    }
}
