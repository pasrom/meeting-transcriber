#if !APPSTORE
    import Foundation

    /// A hook as whoever hands out the events sees it: the user's own and the
    /// ready-made ones alike.
    package protocol HookSubscriber: Sendable {
        var id: UUID { get }
        /// What is started. An event that waits is sent by this one or not at all.
        var program: HookProgram { get }
        /// Whether the user agreed to this event going to this hook.
        func accepts(_ event: String) -> Bool
    }

    extension HookConfiguration: HookSubscriber {
        package var program: HookProgram {
            .file(path)
        }
    }

    private struct BuiltInHookSubscriber: HookSubscriber {
        let hook: BuiltInHook
        let program: HookProgram

        var id: UUID {
            hook.id
        }

        func accepts(_ event: String) -> Bool {
            hook.accepts(event)
        }
    }

    @MainActor
    package extension AppSettings {
        /// Every hook on either list.
        var hookSubscribers: [any HookSubscriber] {
            let builtIn = builtInHooks.hooks.map { hook in
                BuiltInHookSubscriber(hook: hook, program: .builtIn(BuiltInHookProgram(hook, destination: storedDestination(hook.instance))))
            }
            return builtIn + hooks
        }
    }
#endif
