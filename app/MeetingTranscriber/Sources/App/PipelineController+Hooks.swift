#if !APPSTORE
    import Automation
    import Core

    extension PipelineController {
        /// The dispatcher reads the list of hooks as it is at every event and
        /// every start, and hears of each change.
        static func makeHooks(
            settings: AppSettings, notifier: any AppNotifying, run: @escaping HookDispatcher.Run,
        ) -> HookDispatcher {
            let hooks = HookDispatcher(hooks: { [settings] in settings.hooks }, notifier: notifier, run: run)
            settings.onHooksChanged = { [weak hooks] in hooks?.hooksChanged() }
            return hooks
        }
    }
#endif
