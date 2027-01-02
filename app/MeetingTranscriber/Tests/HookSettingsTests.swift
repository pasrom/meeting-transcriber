#if !APPSTORE
    @testable import Core
    import XCTest

    /// The stored list of hooks and the ways to change it.
    @MainActor
    final class HookSettingsTests: XCTestCase {
        // swiftlint:disable:next implicitly_unwrapped_optional
        private var defaults: UserDefaults!

        override func setUp() async throws {
            try await super.setUp()
            let suite = "HookSettingsTests-\(getpid())-\(UUID().uuidString)"
            defaults = try XCTUnwrap(DefaultsSuite.open(suite))
            addTeardownBlock { DefaultsSuite.remove(suite) }
        }

        override func tearDown() async throws {
            defaults = nil
            try await super.tearDown()
        }

        private func reload() -> AppSettings {
            AppSettings(defaults: defaults)
        }

        private func store(_ json: String) {
            defaults.set(Data(json.utf8), forKey: "hooks")
        }

        func testNobodyHasAHookByDefault() {
            XCTAssertEqual(reload().hooks, [])
        }

        /// Each event is a choice of its own, made after the program was added.
        func testANewHookIsOnAndGetsNothingYet() throws {
            let settings = reload()
            XCTAssertTrue(settings.addHook(at: "/bin/archive"))
            let hook = try XCTUnwrap(settings.hooks.first)
            XCTAssertEqual(hook.path, "/bin/archive")
            XCTAssertTrue(hook.isEnabled)
            XCTAssertEqual(hook.events, [])
        }

        func testTheListSurvivesARelaunch() throws {
            defaults = InMemoryDefaults()
            let settings = reload()
            settings.addHook(at: "/bin/a")
            settings.addHook(at: "/bin/b")
            let id = try XCTUnwrap(settings.hooks.first?.id)
            settings.setHook(id, enabled: false)
            settings.setHook(id, gets: "notes.finished", true)

            XCTAssertEqual(reload().hooks, settings.hooks)
            XCTAssertEqual(reload().hooks.first, HookConfiguration(path: "/bin/a", isEnabled: false, events: ["notes.finished"], id: id))
        }

        /// Two entries would run the program twice for every event.
        func testTheSamePathIsNotAddedTwice() {
            let settings = reload()
            settings.addHook(at: "/bin/a")
            XCTAssertFalse(settings.addHook(at: "/bin/a"))
            XCTAssertEqual(settings.hooks.count, 1)
        }

        /// Whoever stops programs has to hear of every way the list can change,
        /// and find the list changed already.
        func testEveryChangeIsReportedAfterItHappened() throws {
            let settings = reload()
            settings.addHook(at: "/bin/a")
            let id = try XCTUnwrap(settings.hooks.first?.id)
            let changes: [(String, () -> Void)] = [
                ("add", { settings.addHook(at: "/bin/b") }),
                ("event on", { settings.setHook(id, gets: "notes.finished", true) }),
                ("event off", { settings.setHook(id, gets: "notes.finished", false) }),
                ("names on", { settings.setHook(id, suggestsNames: true) }),
                ("names off", { settings.setHook(id, suggestsNames: false) }),
                ("off", { settings.setHook(id, enabled: false) }),
                ("on", { settings.setHook(id, enabled: true) }),
                ("remove", { settings.removeHook(id) }),
            ]
            for (name, change) in changes {
                var seen: [[HookConfiguration]] = []
                let before = settings.hooks
                settings.onHooksChanged = { seen.append(settings.hooks) }
                change()
                settings.onHooksChanged = nil
                XCTAssertNotEqual(settings.hooks, before, name)
                XCTAssertEqual(seen, [settings.hooks], name)
            }
        }

        // MARK: - Speaker names

        /// Under a key of its own, so what another version has in the list of events
        /// is no consent to this.
        func testConsentToSuggestNamesIsStoredByItself() throws {
            defaults = InMemoryDefaults()
            store(#"""
            [{"id":"0B0E3C1E-55B5-4B0D-9C65-0C6A2C4E8F10","path":"/bin/a","enabled":true,"events":["names.requested"]}]
            """#)
            let settings = reload()
            let id = try XCTUnwrap(settings.hooks.first?.id)
            XCTAssertEqual(settings.hooks.first?.suggestsNames, false)

            settings.setHook(id, suggestsNames: true)
            XCTAssertEqual(reload().hooks.first?.suggestsNames, true)
            XCTAssertEqual(reload().hooks.first?.events, ["names.requested"])
            settings.setHook(id, suggestsNames: false)
            XCTAssertEqual(reload().hooks.first?.suggestsNames, false)
        }

        func testOnlyOneHookThatIsOnCanSuggestNames() {
            defaults = InMemoryDefaults()
            let settings = reload()
            settings.addHook(at: "/bin/a")
            settings.addHook(at: "/bin/b")
            let (first, second) = (settings.hooks[0].id, settings.hooks[1].id)
            settings.setHook(first, suggestsNames: true)
            settings.setHook(second, suggestsNames: true)
            XCTAssertEqual(settings.hooks.map(\.suggestsNames), [true, false])

            settings.setHook(first, enabled: false)
            XCTAssertNil(settings.hooks.suggestingNames)
            settings.setHook(second, suggestsNames: true)
            XCTAssertEqual(settings.hooks.suggestingNames?.id, second, "one that is off blocks nobody")

            var changes = 0
            settings.onHooksChanged = { changes += 1 }
            settings.setHook(first, enabled: true)
            XCTAssertEqual(settings.hooks.suggestingNames?.id, second, "the one that may now stays it")
            XCTAssertEqual(settings.hooks.map(\.suggestsNames), [false, true], "the consent from before was for a time without the other")
            XCTAssertEqual(settings.hooks.map(\.isEnabled), [true, true])
            XCTAssertEqual(changes, 1, "nobody sees a list with two")

            settings.setHook(second, enabled: true)
            settings.setHook(second, enabled: false)
            settings.setHook(second, enabled: true)
            XCTAssertEqual(settings.hooks.map(\.suggestsNames), [false, true], "off and on again takes no consent when no other has it")
        }

        /// No way through Settings leads there, but software can write the list.
        func testOfSeveralStoredConsentsTheFirstThatIsOnCounts() {
            defaults = InMemoryDefaults()
            store(#"""
            [{"id":"0B0E3C1E-55B5-4B0D-9C65-0C6A2C4E8F10","path":"/bin/a","enabled":false,"events":[],"suggestsNames":true},
             {"id":"0B0E3C1E-55B5-4B0D-9C65-0C6A2C4E8F11","path":"/bin/b","enabled":true,"events":[],"suggestsNames":true},
             {"id":"0B0E3C1E-55B5-4B0D-9C65-0C6A2C4E8F12","path":"/bin/c","enabled":true,"events":[],"suggestsNames":true}]
            """#)
            let settings = reload()
            XCTAssertEqual(settings.hooks.suggestingNames?.path, "/bin/b")
            settings.setHook(settings.hooks[2].id, suggestsNames: false)
            XCTAssertEqual(settings.hooks.map(\.suggestsNames), [true, true, false], "a box can always be cleared")
        }

        // MARK: - The stored form

        /// The list as this version writes it, so that a later one can be
        /// tested against it.
        func testTheStoredForm() throws {
            store(#"[{"enabled":true,"events":["notes.finished"],"id":"0B0E3C1E-55B5-4B0D-9C65-0C6A2C4E8F10","path":"/bin/a"}]"#)
            let settings = reload()
            XCTAssertEqual(settings.hooks, try [HookConfiguration(
                path: "/bin/a", isEnabled: true, events: ["notes.finished"],
                id: XCTUnwrap(UUID(uuidString: "0B0E3C1E-55B5-4B0D-9C65-0C6A2C4E8F10")),
            )])
        }

        /// An event only another version of the app knows, and a field it added,
        /// do not cost the user the hook, and the event is still there after
        /// this version has written the list.
        func testWhatAnotherVersionAddedDoesNotGetInTheWay() throws {
            defaults = InMemoryDefaults()
            store(#"""
            [{"id":"0B0E3C1E-55B5-4B0D-9C65-0C6A2C4E8F10","path":"/bin/a","enabled":true,
              "events":["notes.finished","transcript.finished"],"hook_api_version":"0.2.0"}]
            """#)
            let settings = reload()
            try settings.setHook(XCTUnwrap(settings.hooks.first?.id), gets: "notes.finished", false)
            XCTAssertEqual(reload().hooks.map(\.events), [["transcript.finished"]])
        }

        /// One that cannot be read costs only itself; one that repeats another
        /// is left out; what is missing is not consent.
        func testADamagedListKeepsWhatCanBeRead() {
            defaults = InMemoryDefaults()
            store(#"""
            [{"path":"/bin/no-id","enabled":true},
             {"id":"0B0E3C1E-55B5-4B0D-9C65-0C6A2C4E8F10","path":"/bin/a"},
             {"id":"0B0E3C1E-55B5-4B0D-9C65-0C6A2C4E8F10","path":"/bin/same-id","enabled":true},
             {"id":"6F9619FF-8B86-4D01-B42D-00CF4FC964FF","path":"/bin/a","enabled":true}]
            """#)
            let hooks = reload().hooks
            XCTAssertEqual(hooks.map(\.path), ["/bin/a"])
            XCTAssertEqual(hooks.first?.isEnabled, false)
            XCTAssertEqual(hooks.first?.events, [])

            store("not a list")
            XCTAssertEqual(reload().hooks, [])
        }

        /// The next change writes the list without what was left out, so the
        /// list as it was stays readable for whoever has to repair it. It is
        /// not read again by the app.
        func testAListWithDroppedEntriesIsKeptAside() {
            defaults = InMemoryDefaults()
            let damaged = #"[{"path":"/bin/no-id"},{"id":"0B0E3C1E-55B5-4B0D-9C65-0C6A2C4E8F10","path":"/bin/a"}]"#
            for stored in [damaged, "not a list"] {
                store(stored)
                reload().addHook(at: "/bin/b")
                XCTAssertFalse(reload().hooks.contains { $0.path == "/bin/no-id" })
                XCTAssertEqual(defaults.data(forKey: "hooksBeforeRepair"), Data(stored.utf8))
            }
        }

        func testAListThatCanBeReadIsNotKeptAside() {
            reload().addHook(at: "/bin/a")
            XCTAssertEqual(reload().hooks.count, 1, "test premise")
            XCTAssertNil(defaults.data(forKey: "hooksBeforeRepair"))
        }
    }
#endif
