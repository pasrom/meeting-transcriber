import XCTest

final class WrittenOnceDefaultsTests: XCTestCase {
    private var suite = ""
    private var defaults = UserDefaults()

    override func setUpWithError() throws {
        try super.setUpWithError()
        suite = "WrittenOnceDefaultsTests-\(getpid())-\(UUID().uuidString)"
        defaults = try open()
    }

    private func open() throws -> UserDefaults {
        try XCTUnwrap(DefaultsSuite.open(suite))
    }

    override func tearDown() {
        DefaultsSuite.remove(suite)
        super.tearDown()
    }

    /// Fails unless `read` fails with the message that names the way out.
    private func expectFailure(_ what: String, _ read: () -> Void) {
        let options = XCTExpectedFailure.Options()
        options.issueMatcher = { [suite] in $0.compactDescription.contains("InMemoryDefaults()") && $0.compactDescription.contains(suite) }
        XCTExpectFailure(what, options: options, failingBlock: read)
    }

    func testAReadAfterASecondWriteOrARemovalFails() {
        defaults.set("first", forKey: "written")
        defaults.set("second", forKey: "written")
        expectFailure("a second write") { _ = defaults.string(forKey: "written") }

        defaults.set("first", forKey: "removed")
        defaults.removeObject(forKey: "removed")
        expectFailure("a removal") { _ = defaults.object(forKey: "removed") }
    }

    /// None of them may get past the three calls the class overrides.
    func testEveryTypedCallCounts() {
        let url = URL(fileURLWithPath: "/tmp")
        let calls: [(String, (String) -> Void, (String) -> Void)] = [
            ("Bool", { self.defaults.set(true, forKey: $0) }, { _ = self.defaults.bool(forKey: $0) }),
            ("Int", { self.defaults.set(7, forKey: $0) }, { _ = self.defaults.integer(forKey: $0) }),
            ("Float", { self.defaults.set(Float(7), forKey: $0) }, { _ = self.defaults.float(forKey: $0) }),
            ("Double", { self.defaults.set(7.5, forKey: $0) }, { _ = self.defaults.double(forKey: $0) }),
            ("URL", { self.defaults.set(url, forKey: $0) }, { _ = self.defaults.url(forKey: $0) }),
            ("Data", { self.defaults.set(Data([7]), forKey: $0) }, { _ = self.defaults.data(forKey: $0) }),
            ("array", { self.defaults.set([7], forKey: $0) }, { _ = self.defaults.array(forKey: $0) }),
            ("strings", { self.defaults.set(["7"], forKey: $0) }, { _ = self.defaults.stringArray(forKey: $0) }),
            ("dictionary", { self.defaults.set(["7": 7], forKey: $0) }, { _ = self.defaults.dictionary(forKey: $0) }),
            ("key-value coding", { self.defaults.setValuesForKeys([$0: 7]) }, { _ = self.defaults.value(forKey: $0) }),
        ]
        for (type, write, read) in calls {
            defaults.set("first", forKey: type)
            write(type)
            expectFailure(type) { read(type) }
        }
    }

    /// The guard fails the test that reads, so a call without an assertion says
    /// that it reported nothing.
    func testOtherReadsAreNotReported() throws {
        XCTAssertNil(defaults.object(forKey: "key"))
        defaults.set("first", forKey: "key")
        defaults.set("first", forKey: "key")
        XCTAssertEqual(defaults.string(forKey: "key"), "first", "the same value again")

        defaults.set("second", forKey: "key")
        defaults.set("other", forKey: "other")
        XCTAssertEqual(defaults.string(forKey: "other"), "other", "another key")
        // Another instance. Not its value, which would rest on the luck this class is about.
        _ = try open().string(forKey: "key")
    }
}
