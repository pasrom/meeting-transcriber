#if !APPSTORE
    @testable import Automation

    extension HookNameQuestions {
        /// For settings in a test that asks no hook.
        static var idle: HookNameQuestions {
            HookNameQuestions(hooks: { [] }, speakers: { _ in nil }, suggest: { _, _ in }, run: { _, _ in HookRun(outcome: .stopped) })
        }
    }
#endif
