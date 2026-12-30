#if !APPSTORE
    @testable import Core
    import XCTest

    /// The ready-made hooks the user set up: how they are stored, and where the
    /// address and the secret of a webhook are.
    @MainActor
    final class BuiltInHookSettingsTests: XCTestCase {
        private let store = BuiltInHookStore()

        private func stored() throws -> [[String: Any]] {
            let data = try XCTUnwrap(store.defaults.data(forKey: "builtInHooks"))
            return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        }

        /// The same text for the same JSON.
        private func canonical(_ json: Data) throws -> String? {
            let object = try JSONSerialization.jsonObject(with: json, options: .fragmentsAllowed)
            let data = try JSONSerialization.data(withJSONObject: object, options: [.fragmentsAllowed, .sortedKeys])
            return String(bytes: data, encoding: .utf8)
        }

        // MARK: - The list

        func testNobodyHasOneByDefault() {
            XCTAssertEqual(store.reload().builtInHooks.hooks, [])
        }

        func testEveryKindSurvivesARelaunch() async throws {
            let settings = store.reload()
            try await settings.addBuiltInHook(.copyNotes(folder: "/a", transcript: true), events: ["notes.finished"])
            let off = try await settings.addBuiltInHook(.obsidian(folder: "/b"), events: ["notes.finished"])
            settings.setBuiltInHook(off, enabled: false)
            try await settings.addBuiltInHook(.webhook(notes: true, transcript: false), events: store.both, to: store.address)

            XCTAssertEqual(settings.builtInHooks.hooks.map(\.isEnabled), [true, false, true])
            XCTAssertEqual(store.reload().builtInHooks, settings.builtInHooks)
        }

        /// A version without them reads and writes only its own key.
        func testTheUsersOwnHooksAreStoredApart() async throws {
            let settings = store.reload()
            settings.addHook(at: "/bin/a")
            let own = try XCTUnwrap(store.defaults.data(forKey: "hooks"))
            try await settings.addBuiltInHook(.obsidian(folder: "/b"), events: ["notes.finished"])
            XCTAssertEqual(store.defaults.data(forKey: "hooks"), own)

            let builtIn = try XCTUnwrap(store.defaults.data(forKey: "builtInHooks"))
            settings.addHook(at: "/bin/b")
            XCTAssertEqual(store.defaults.data(forKey: "builtInHooks"), builtIn)
            XCTAssertEqual(store.reload().hooks.count, 2)
        }

        /// As this version writes it, so that a later one can be tested against it.
        func testTheStoredForm() throws {
            let json = #"""
            [{"builtin":"copy-notes","consent":1,"enabled":true,"events":["notes.finished"],"id":"0B0E3C1E-55B5-4B0D-9C65-0C6A2C4E8F10",
              "instance":"6F9619FF-8B86-4D01-B42D-00CF4FC964FF","settings":{"folder":"/Users/me/Notes","transcript":"yes"}}]
            """#
            store.defaults.set(Data(json.utf8), forKey: "builtInHooks")
            let settings = store.reload()
            let hook = try XCTUnwrap(settings.builtInHooks.hooks.first)
            XCTAssertEqual(hook.settings, .copyNotes(folder: "/Users/me/Notes", transcript: true))
            XCTAssertEqual(hook.instance.uuidString, "6F9619FF-8B86-4D01-B42D-00CF4FC964FF")
            XCTAssertTrue(hook.accepts("notes.finished"))

            settings.setBuiltInHook(hook.id, enabled: true)
            XCTAssertEqual(try canonical(XCTUnwrap(store.defaults.data(forKey: "builtInHooks"))), try canonical(Data(json.utf8)))
        }

        /// What another version wrote, or somebody damaged, is not run and not
        /// lost, also after this version has written the list.
        func testAnEntryThatCannotBeReadIsKeptAndNotRun() async throws {
            let good = """
            "consent":1,"enabled":true,"id":"0B0E3C1E-55B5-4B0D-9C65-0C6A2C4E8F10","instance":"6F9619FF-8B86-4D01-B42D-00CF4FC964FF"
            """
            let note = #""events":["notes.finished"]"#
            let bad = [
                "an unknown kind": #"{\#(good),\#(note),"builtin":"calendar","settings":{"folder":"/a"}}"#,
                "an unknown setting": #"{\#(good),\#(note),"builtin":"obsidian","settings":{"folder":"/a","tags":"yes"}}"#,
                "an unknown value": #"{\#(good),\#(note),"builtin":"copy-notes","settings":{"folder":"/a","transcript":"later"}}"#,
                "an unknown field": #"{\#(good),\#(note),"builtin":"obsidian","settings":{"folder":"/a"},"only_on":"Monday"}"#,
                "an unknown event": #"{\#(good),"events":["transcript.finished"],"builtin":"obsidian","settings":{"folder":"/a"}}"#,
                "a second setting in one": #"{\#(good),\#(note),"builtin":"obsidian","settings":{"folder":"/a\ntest = yes"}}"#,
                "no consent": #"{"enabled":true,\#(note),"builtin":"obsidian","settings":{"folder":"/a"}}"#,
                "no object": #""obsidian""#,
            ]
            for (name, entry) in bad {
                store.defaults.set(Data("[\(entry)]".utf8), forKey: "builtInHooks")
                let settings = store.reload()
                XCTAssertEqual(settings.builtInHooks.hooks, [], name)
                XCTAssertEqual(settings.builtInHooks.unreadable.count, 1, name)

                try await settings.addBuiltInHook(.obsidian(folder: "/b"), events: ["notes.finished"])
                XCTAssertEqual(store.reload().builtInHooks.hooks.count, 1, name)
                let list = try JSONSerialization.jsonObject(with: XCTUnwrap(store.defaults.data(forKey: "builtInHooks"))) as? [Any]
                let kept = try JSONSerialization.data(withJSONObject: XCTUnwrap(list?.last), options: .fragmentsAllowed)
                XCTAssertEqual(try canonical(kept), try canonical(Data(entry.utf8)), name)
            }
        }

        func testOneThatRepeatsAnotherIsNotRun() async throws {
            let settings = store.reload()
            try await settings.addBuiltInHook(.obsidian(folder: "/a"), events: ["notes.finished"])
            let entry = try stored()[0]
            for (name, repeated) in [("both", []), ("the instance", ["id"]), ("the ID", ["instance"])] {
                var other = entry
                for field in repeated {
                    other[field] = UUID().uuidString
                }
                try store.defaults.set(JSONSerialization.data(withJSONObject: [entry, other]), forKey: "builtInHooks")
                XCTAssertEqual(store.reload().builtInHooks.hooks.count, 1, name)
                XCTAssertEqual(store.reload().builtInHooks.unreadable.count, 1, name)
            }
        }

        /// A webhook and an entry that repeats it, as an edited list can have.
        private func addRepeatedWebhook() async throws -> (AppSettings, BuiltInHook) {
            let hook = try await store.addWebhook(store.reload())
            let entry = try stored()[0]
            try store.defaults.set(JSONSerialization.data(withJSONObject: [entry, entry]), forKey: "builtInHooks")
            return (store.reload(), hook)
        }

        /// Both have the same address and memory, which stay while one of them does.
        func testRemovingARepeatedEntryLeavesTheHookItsAddress() async throws {
            let (settings, hook) = try await addRepeatedWebhook()
            var retired: [UUID] = []
            settings.onHookInstanceRetired = { retired.append($0) }

            try settings.removeUnreadableBuiltInHook(XCTUnwrap(settings.builtInHooks.unreadable.first))
            settings.finishSavingAPIKeysBeforeQuit()

            XCTAssertNotNil(store.keychain[store.account(hook)])
            XCTAssertEqual(retired, [])
            XCTAssertEqual(settings.builtInHooks.hooks, [hook])
            settings.removeBuiltInHook(hook.id)
            settings.finishSavingAPIKeysBeforeQuit()
            XCTAssertNil(store.keychain[store.account(hook)])
            XCTAssertEqual(retired, [hook.instance])
        }

        func testARepeatedEntryDoesNotTakeThePlaceOfARemovedHook() async throws {
            let (settings, hook) = try await addRepeatedWebhook()

            settings.removeBuiltInHook(hook.id)
            settings.finishSavingAPIKeysBeforeQuit()

            let later = store.reload()
            XCTAssertEqual(later.builtInHooks.hooks, [], "it runs, though the user removed it")
            let entry = try XCTUnwrap(later.builtInHooks.unreadable.first)
            XCTAssertEqual(entry.name, "webhook")
            later.removeUnreadableBuiltInHook(entry)
            later.finishSavingAPIKeysBeforeQuit()
            XCTAssertNil(store.keychain[store.account(hook)])
        }

        func testSomethingThatIsNoListIsKeptAside() async throws {
            store.defaults.set(Data("not a list".utf8), forKey: "builtInHooks")
            let settings = store.reload()
            XCTAssertEqual(settings.builtInHooks.hooks, [])
            try await settings.addBuiltInHook(.obsidian(folder: "/a"), events: ["notes.finished"])
            XCTAssertEqual(store.defaults.data(forKey: "builtInHooksBeforeRepair"), Data("not a list".utf8))
        }

        func testAnEntryThatCannotBeReadCanBeRemoved() throws {
            let instance = "6F9619FF-8B86-4D01-B42D-00CF4FC964FF"
            store.keychain["hook-\(instance)"] = "of a later version"
            store.defaults.set(Data(#"[{"builtin":"calendar","instance":"\#(instance)"}]"#.utf8), forKey: "builtInHooks")
            let settings = store.reload()
            let entry = try XCTUnwrap(settings.builtInHooks.unreadable.first)
            XCTAssertEqual(entry.name, "calendar")

            settings.removeUnreadableBuiltInHook(entry)
            settings.finishSavingAPIKeysBeforeQuit()

            XCTAssertEqual(store.reload().builtInHooks.unreadable, [])
            XCTAssertNil(store.keychain["hook-\(instance)"])
        }

        // MARK: - Consent

        /// Equal and not "at least": after a downgrade the text is another one too.
        func testAConsentToAnotherTextStartsNothing() async throws {
            let settings = store.reload()
            try await settings.addBuiltInHook(.obsidian(folder: "/a"), events: ["notes.finished"])
            for number in [0, 2] {
                var entry = try stored()[0]
                entry["consent"] = number
                try store.defaults.set(JSONSerialization.data(withJSONObject: [entry]), forKey: "builtInHooks")
                let changed = store.reload()
                let hook = try XCTUnwrap(changed.builtInHooks.hooks.first)
                XCTAssertFalse(hook.hasConsent)
                changed.setBuiltInHook(hook.id, enabled: true)
                XCTAssertEqual(changed.builtInHooks.hooks.first?.accepts("notes.finished"), false, "\(number): switching it on is no consent")

                try await changed.changeBuiltInHook(hook.id, to: hook.settings, events: hook.events)
                XCTAssertEqual(changed.builtInHooks.hooks.first?.accepts("notes.finished"), true)
            }
        }

        func testItAcceptsOnlyWhatWasTurnedOn() async throws {
            let settings = store.reload()
            let id = try await settings.addBuiltInHook(.webhook(notes: false, transcript: false), events: ["recording.finished"], to: store.address)
            let hook = try XCTUnwrap(settings.builtInHooks.hooks.first)
            XCTAssertTrue(hook.accepts("recording.finished"))
            XCTAssertFalse(hook.accepts("notes.finished"))
            settings.setBuiltInHook(id, enabled: false)
            XCTAssertEqual(settings.builtInHooks.hooks.first?.accepts("recording.finished"), false)
        }

        // MARK: - Address and secret

        func testAddressAndSecretAreInOneKeychainEntryAndNowhereElse() async throws {
            let settings = store.reload()
            let hook = try await store.addWebhook(settings)

            let entry = try XCTUnwrap(store.keychain[store.account(hook)])
            XCTAssertTrue(entry.contains("T0K3N") && entry.contains("s3cret"), entry)
            for (key, value) in store.defaults.stored {
                let text = (value as? Data).map { String(bytes: $0, encoding: .utf8) ?? "" } ?? "\(value)"
                XCTAssertFalse(text.contains("T0K3N") || text.contains("s3cret") || text.contains("hooks.example.com"), key)
            }
            let destination = await store.reload().destination(of: hook)
            XCTAssertEqual(destination, store.address)
        }

        /// In whatever it is part of.
        func testPrintingADestinationShowsNothing() {
            var dumped = ""
            dump([store.address], to: &dumped)
            for text in ["\(store.address)", String(reflecting: store.address), "\([store.address as HookDestination?])", dumped] {
                XCTAssertFalse(text.contains("example") || text.contains("s3cret"), text)
            }
        }

        func testAnotherAddressClearsTheSecret() {
            var destination = store.address
            destination.url += "/"
            XCTAssertNil(destination.secret)
            destination.secret = "another"
            destination.url = "\(store.address.url)/"
            XCTAssertEqual(destination.secret, "another", "the same address")
            destination.secret = ""
            XCTAssertNil(destination.secret, "an empty secret is none")
            XCTAssertNil(HookDestination(url: "https://a", secret: "").secret)
        }

        func testWhenTheKeychainRefusesNothingIsAddedOrChanged() async throws {
            let settings = store.reload()
            let hook = try await store.addWebhook(settings)
            let before = settings.builtInHooks
            store.keychain.refuse(writes: true)

            let added = await store.problem { try await store.addWebhook(settings) }
            let changed = await store.problem {
                try await settings.changeBuiltInHook(
                    hook.id, to: .webhook(notes: true, transcript: true), events: store.both, destination: HookDestination(url: "https://b"),
                )
            }

            XCTAssertEqual([added, changed], [.keychain, .keychain])
            XCTAssertEqual(settings.builtInHooks, before)
        }

        // MARK: - What is refused

        func testWhatTheScriptsWouldRefuseIsNotSaved() async throws {
            let settings = store.reload()
            let notes: Set = ["notes.finished"]
            let web = BuiltInHookSettings.webhook(notes: false, transcript: false)
            let attempts: [(BuiltInHookProblem, BuiltInHookSettings, Set<String>, HookDestination?)] = [
                (.folder, .obsidian(folder: "Notes"), notes, nil),
                (.folder, .copyNotes(folder: "/a\ntest = yes", transcript: false), notes, nil),
                (.address, web, store.both, HookDestination(url: "ftp://a")),
                (.secret, web, store.both, HookDestination(url: "https://a", secret: "a\nb")),
                (.address, web, store.both, nil),
                (.address, .obsidian(folder: "/a"), notes, store.address),
                (.events, .obsidian(folder: "/a"), [], nil),
                (.events, .obsidian(folder: "/a"), ["recording.finished"], nil),
            ]
            for (expected, hook, events, destination) in attempts {
                let problem = await store.problem { try await settings.addBuiltInHook(hook, events: events, to: destination) }
                XCTAssertEqual(problem, expected, "\(hook) \(events)")
            }
            XCTAssertEqual(settings.builtInHooks.hooks, [])
            XCTAssertTrue(store.keychain.calls.isEmpty, "saved before it was looked at")

            let id = try await settings.addBuiltInHook(.obsidian(folder: "/a"), events: notes)
            let changed = await store.problem { try await settings.changeBuiltInHook(id, to: .obsidian(folder: "b"), events: notes) }
            XCTAssertEqual(changed, .folder)
        }

        /// Else the list would say "..", and the files would be somewhere else.
        func testAFolderIsNamedByItself() async {
            let settings = store.reload()
            for folder in ["/b/../a", "/a/..", "/a/.", "/./a"] {
                let problem = await store.problem { try await settings.addBuiltInHook(.obsidian(folder: folder), events: ["notes.finished"]) }
                XCTAssertEqual(problem, .folder, folder)
            }
            for folder in ["/a/..b", "/a/.b", "/a/b."] {
                XCTAssertNil(BuiltInHookSettings.obsidian(folder: folder).problem, folder)
            }
        }

        /// The second of a kind would find the same files there, or write them again.
        func testAFolderIsTakenOncePerKind() async throws {
            let settings = store.reload()
            let notes: Set = ["notes.finished"]
            let id = try await settings.addBuiltInHook(.obsidian(folder: "/a"), events: notes)
            let again = await store.problem { try await settings.addBuiltInHook(.obsidian(folder: "/a"), events: notes) }
            XCTAssertEqual(again, .sameFolder)
            for folder in ["/a/", "//a"] {
                let again = await store.problem { try await settings.addBuiltInHook(.obsidian(folder: folder), events: notes) }
                XCTAssertEqual(again, .sameFolder, folder)
            }
            try await settings.addBuiltInHook(.copyNotes(folder: "/a", transcript: false), events: notes)
            try await settings.changeBuiltInHook(id, to: .obsidian(folder: "/a"), events: notes)
            // One folder on the usual volume of a Mac. The rare one that has both is
            // refused as well.
            try await settings.addBuiltInHook(.obsidian(folder: "/\u{E9}"), events: notes)
            let other = await store.problem { try await settings.addBuiltInHook(.obsidian(folder: "/e\u{301}"), events: notes) }
            XCTAssertEqual(other, .sameFolder)
        }
    }
#endif
