#if !APPSTORE
    @testable import Core
    import XCTest

    /// What changing or removing a ready-made hook does to its instance and to
    /// its entry in the Keychain, also while macOS asks the user about that.
    @MainActor
    final class BuiltInHookChangeTests: XCTestCase {
        private let store = BuiltInHookStore()

        /// What the script remembers, and the store.address, belong to one destination.
        func testAnotherDestinationIsAnotherInstance() async throws {
            let settings = store.reload()
            var retired: [UUID] = []
            settings.onHookInstanceRetired = { retired.append($0) }
            let folder = try await settings.addBuiltInHook(.copyNotes(folder: "/a", transcript: false), events: ["notes.finished"])
            let first = try XCTUnwrap(settings.builtInHooks.hooks.first?.instance)
            try await settings.changeBuiltInHook(folder, to: .copyNotes(folder: "/a", transcript: true), events: ["notes.finished"])
            XCTAssertEqual(settings.builtInHooks.hooks.first?.instance, first, "the folder is the same")
            XCTAssertEqual(settings.builtInHooks.hooks.first?.settings, .copyNotes(folder: "/a", transcript: true))
            try await settings.changeBuiltInHook(folder, to: .copyNotes(folder: "/b", transcript: true), events: ["notes.finished"])
            XCTAssertNotEqual(settings.builtInHooks.hooks.first?.instance, first)
            XCTAssertEqual(retired, [first])

            let old = try await store.addWebhook(settings)
            try await settings.changeBuiltInHook(old.id, to: old.settings, events: store.both, destination: HookDestination(url: "https://b"))
            let new = try XCTUnwrap(settings.builtInHooks.hooks.last)
            settings.finishSavingAPIKeysBeforeQuit()
            XCTAssertNotEqual(new.instance, old.instance)
            XCTAssertEqual(retired, [first, old.instance])
            XCTAssertNil(store.keychain[store.account(old)], "the old address stayed in the Keychain")
            let destination = await settings.destination(of: new)
            XCTAssertEqual(destination, HookDestination(url: "https://b"))
        }

        /// A new secret is the usual reason to run failed events again, so it
        /// changes nothing about the hook.
        func testANewSecretAloneChangesOnlyTheKeychain() async throws {
            let settings = store.reload()
            let hook = try await store.addWebhook(settings)
            settings.onHooksChanged = { XCTFail("told of a change") }

            try await settings.changeBuiltInHook(
                hook.id, to: hook.settings, events: hook.events, destination: HookDestination(url: store.address.url, secret: "new"),
            )

            XCTAssertEqual(settings.builtInHooks.hooks, [hook])
            let destination = await settings.destination(of: hook)
            XCTAssertEqual(destination?.secret, "new")
        }

        /// A server tells them apart, and `String` does not.
        func testTheSameTextInOtherBytesIsAnotherDestination() async throws {
            let (one, other) = ("https://a/\u{E9}", "https://a/e\u{301}")
            XCTAssertEqual(one, other, "test premise")
            XCTAssertNotEqual(HookDestination(url: one), HookDestination(url: other))
            XCTAssertNotEqual(HookDestination(url: "https://a", secret: "\u{E9}"), HookDestination(url: "https://a", secret: "e\u{301}"))
            XCTAssertNotEqual(BuiltInHookSettings.obsidian(folder: "/\u{E9}"), .obsidian(folder: "/e\u{301}"))
            var destination = HookDestination(url: one, secret: "s3cret")
            destination.url = other
            XCTAssertNil(destination.secret)

            let settings = store.reload()
            let web = BuiltInHookSettings.webhook(notes: false, transcript: false)
            let id = try await settings.addBuiltInHook(web, events: store.both, to: HookDestination(url: one))
            let before = settings.builtInHooks.hooks[0].instance
            try await settings.changeBuiltInHook(id, to: web, events: store.both, destination: HookDestination(url: other))
            XCTAssertNotEqual(settings.builtInHooks.hooks[0].instance, before)
            let saved = await settings.destination(of: settings.builtInHooks.hooks[0])
            XCTAssertEqual(try XCTUnwrap(saved).url.utf8.count, other.utf8.count)

            let folder = try await settings.addBuiltInHook(.obsidian(folder: "/\u{E9}"), events: ["notes.finished"])
            let first = settings.builtInHooks.hooks[1].instance
            try await settings.changeBuiltInHook(folder, to: .obsidian(folder: "/e\u{301}"), events: ["notes.finished"])
            XCTAssertNotEqual(settings.builtInHooks.hooks[1].instance, first)
        }

        /// Both happen, one after the other: what the second leaves alone or takes
        /// over is what the first really saved.
        func testChangesOfOneHookHappenOneAfterTheOther() async throws {
            for held in [StandInKeychain.Call.Kind.read, .write] {
                let settings = store.reload()
                let hook = try await store.addWebhook(settings)
                let new = HookDestination(url: store.address.url, secret: "new")
                let others = Set(store.keychain.calls.map(\.account)).subtracting([store.account(hook)])
                store.keychain.ask(about: store.account(hook), for: [held])
                let first = store.startChange(settings, hook, to: new)
                await waitFor { store.keychain.waiting > 0 }
                let second = Task {
                    await store.problem {
                        try await settings.changeBuiltInHook(
                            hook.id, to: .webhook(notes: true, transcript: true), events: hook.events, destination: new,
                        )
                    }
                }
                try await Task.sleep(for: .milliseconds(100))
                XCTAssertEqual(settings.builtInHooks.hooks, [hook], "\(held): overtaken")
                store.keychain.answer(about: store.account(hook))

                let problems = await [first.value, second.value]
                settings.finishSavingAPIKeysBeforeQuit()
                XCTAssertEqual(problems, [nil, nil], "\(held)")
                let now = settings.builtInHooks.hooks[0]
                XCTAssertEqual(now.settings, .webhook(notes: true, transcript: true), "\(held)")
                let destination = await settings.destination(of: now)
                XCTAssertEqual(destination, new, "\(held)")
                let accounts = Set(store.keychain.calls.map(\.account)).subtracting(others)
                XCTAssertEqual(accounts.filter { store.keychain[$0] != nil }, [store.account(now)], "\(held)")
                settings.removeBuiltInHook(hook.id)
            }
        }

        /// Off means off at once, whatever the Keychain still waits for.
        func testSwitchingAHookOffWhileItIsChangedIsKept() async throws {
            let settings = store.reload()
            let hook = try await store.addWebhook(settings)
            store.keychain.ask(about: store.account(hook))
            let change = store.startChange(settings, hook, to: HookDestination(url: "https://b"))
            await waitFor { store.keychain.waiting > 0 }
            settings.setBuiltInHook(hook.id, enabled: false)
            XCTAssertEqual(settings.builtInHooks.hooks.map(\.isEnabled), [false])
            store.keychain.answer(about: store.account(hook))

            let problem = await change.value
            XCTAssertNil(problem)
            XCTAssertEqual(settings.builtInHooks.hooks.map(\.isEnabled), [false])
            XCTAssertNotEqual(settings.builtInHooks.hooks[0].instance, hook.instance, "test premise")
        }

        /// It says nothing about the store.address, so it must not count as another one.
        func testWhenTheKeychainCannotBeReadNothingIsChanged() async throws {
            let settings = store.reload()
            let hook = try await store.addWebhook(settings)
            store.keychain.refuse(reads: true)

            let problem = await store.problem {
                try await settings.changeBuiltInHook(
                    hook.id, to: hook.settings, events: store.both, destination: HookDestination(url: store.address.url, secret: "new"),
                )
            }

            XCTAssertEqual(problem, .keychain)
            XCTAssertEqual(settings.builtInHooks.hooks, [hook])
            store.keychain.refuse()
            let destination = await settings.destination(of: hook)
            XCTAssertEqual(destination, store.address)
        }

        func testRemovingAHookRemovesItsKeychainEntry() async throws {
            let settings = store.reload()
            let hook = try await store.addWebhook(settings)
            var retired: [UUID] = []
            settings.onHookInstanceRetired = { retired.append($0) }

            settings.removeBuiltInHook(hook.id)
            settings.finishSavingAPIKeysBeforeQuit()

            XCTAssertEqual(store.reload().builtInHooks.hooks, [])
            XCTAssertNil(store.keychain[store.account(hook)])
            XCTAssertEqual(retired, [hook.instance])
        }

        /// macOS can ask the user before it saves, and the hook can be removed
        /// while the question is open.
        func testAnAddressSavedForARemovedHookDoesNotStay() async throws {
            for (url, name) in [("https://b", "another address"), (store.address.url, "another secret")] {
                let settings = store.reload()
                let hook = try await store.addWebhook(settings)
                let others = Set(store.keychain.calls.map(\.account))
                store.keychain.ask(about: store.account(hook))
                let change = store.startChange(settings, hook, to: HookDestination(url: url, secret: "new"))
                await waitFor { store.keychain.waiting > 0 }
                settings.removeBuiltInHook(hook.id)
                store.keychain.answer(about: store.account(hook))

                let problem = await change.value
                settings.finishSavingAPIKeysBeforeQuit()
                XCTAssertEqual(problem, .gone, name)
                for account in others.union(store.keychain.calls.map(\.account)) where account.hasPrefix("hook-") {
                    XCTAssertNil(store.keychain[account], name)
                }
            }
        }

        /// Cancel in the window means that nothing was added, whatever the user
        /// answers macOS after that.
        func testAnAddTakenBackWhileTheKeychainWaitsAddsNothing() async {
            let settings = store.reload()
            store.keychain.askAboutEverything()
            let add = Task { [store] in await store.problem { try await store.addWebhook(settings) } }
            await waitFor { store.keychain.waiting > 0 }
            add.cancel()
            store.keychain.answerEverything()

            let problem = await add.value
            settings.finishSavingAPIKeysBeforeQuit()
            XCTAssertEqual(problem, .gone)
            XCTAssertEqual(settings.builtInHooks.hooks, [])
            XCTAssertEqual(Set(store.keychain.calls.map(\.account)).compactMap { store.keychain[$0] }, [])
        }

        func testEveryChangeIsReportedAfterItHappened() async throws {
            let settings = store.reload()
            let id = try await settings.addBuiltInHook(.obsidian(folder: "/a"), events: ["notes.finished"])
            let changes: [(String, () async throws -> Void)] = [
                ("add", { try await self.store.addWebhook(settings) }),
                ("off", { settings.setBuiltInHook(id, enabled: false) }),
                ("change", { try await settings.changeBuiltInHook(id, to: .obsidian(folder: "/b"), events: ["notes.finished"]) }),
                ("remove", { settings.removeBuiltInHook(id) }),
            ]
            for (name, change) in changes {
                var seen: [BuiltInHookList] = []
                let before = settings.builtInHooks
                settings.onHooksChanged = { seen.append(settings.builtInHooks) }
                try await change()
                settings.onHooksChanged = nil
                XCTAssertNotEqual(settings.builtInHooks, before, name)
                XCTAssertEqual(seen, [settings.builtInHooks], name)
            }
        }
    }
#endif
