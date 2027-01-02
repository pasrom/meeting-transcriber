#if !APPSTORE
    import AppKit
    import Automation
    import Core
    import Observation

    /// What the Hooks section in Settings → Integrations shows and does: picking a
    /// program, asking before it is added, the forms of the ready-made hooks, and
    /// what became of the runs.
    ///
    /// There is one for the app's life, in `PipelineController`. A second one with
    /// the same settings could save an older form over a newer one.
    ///
    /// A reference type so a test holds the object the buttons write to (see
    /// `docs/architecture/gui-testing.md`).
    @MainActor
    @Observable
    final class HooksSettingsModel {
        /// Why a picked program is not added.
        struct Refusal: Equatable {
            let name: String
            let reason: String
        }

        let settings: AppSettings
        let dispatcher: HookDispatcher
        let questions: HookNameQuestions
        /// The picked path the confirmation asks about; nil while it is closed.
        var candidate: String?
        var refusal: Refusal?
        /// The hook whose consent to get what was said is asked about; nil while
        /// that is closed.
        var namesCandidate: HookConfiguration?
        /// The hook whose failures are shown; nil while they are closed.
        var details: Details?
        /// The open form of a ready-made hook.
        private(set) var form: BuiltInHookForm?
        /// The forms of changes on their way to the Keychain, and of those that
        /// could not be saved, which `edit` opens again as they were.
        private(set) var unsaved: [BuiltInHook.ID: BuiltInHookForm] = [:]
        /// Shown before events from before a change go out with the new settings.
        private(set) var askingAgain: RunAgainQuestion?
        /// What the last answer led to, shown once its alert is gone.
        @ObservationIgnored private var nextQuestion: RunAgainQuestion?
        /// The failures an answer came too late for.
        private(set) var nothingRun: [BuiltInHook.ID: Set<UUID>] = [:]
        private(set) var isPicking = false

        @ObservationIgnored private let choose: @MainActor () async -> URL?
        @ObservationIgnored private let formActions: BuiltInHookForm.Actions

        /// What the user is asked about: these failures, and the hook as it is.
        struct RunAgainQuestion {
            /// Tells it from one about the same that is asked later.
            let id = UUID()
            let hook: BuiltInHook
            /// From before a change of the hook.
            let older: Set<UUID>
            let newer: Set<UUID>

            func isAboutTheSame(as other: Self) -> Bool {
                (hook, older, newer) == (other.hook, other.older, other.newer)
            }
        }

        struct Details: Identifiable {
            let id: UUID
            let name: String
        }

        init(
            settings: AppSettings, dispatcher: HookDispatcher, questions: HookNameQuestions, formActions: BuiltInHookForm.Actions? = nil,
            choose: @escaping @MainActor () async -> URL? = HookFilePanel.choose,
        ) {
            self.settings = settings
            self.dispatcher = dispatcher
            self.questions = questions
            self.choose = choose
            self.formActions = formActions ?? .init(choose: HookFilePanel.chooseFolder) { await dispatcher.sendTest($0, to: $1) }
        }

        // MARK: - Ready-made hooks

        func add(_ kind: BuiltInHookKind) {
            form = BuiltInHookForm(kind, settings: settings, actions: formActions)
        }

        func edit(_ hook: BuiltInHook) {
            form = unsaved[hook.id] ?? BuiltInHookForm(hook, settings: settings, actions: formActions)
        }

        /// The form stays open until it is known whether the change is saved. One
        /// that is closed saves nothing: its button is no longer on screen.
        @discardableResult
        func save(_ form: BuiltInHookForm) -> Task<Void, Never>? {
            guard self.form === form, let saving = form.save() else { return nil }
            if let hook = form.hook { unsaved[hook.id] = form }
            return Task {
                guard await saving.value else { return }
                if let hook = form.hook { unsaved[hook.id] = nil }
                if self.form === form { self.form = nil }
            }
        }

        /// Cancel, or Close while a change is being saved, which then goes on.
        func closeForm() {
            guard let form else { return }
            form.close()
            if let hook = form.hook, form.phase != .saving { unsaved[hook.id] = nil }
            self.form = nil
        }

        func remove(_ hook: BuiltInHook) {
            unsaved[hook.id] = nil
            nothingRun[hook.id] = nil
            settings.removeBuiltInHook(hook.id)
        }

        /// Runs the failed events again, or asks first when some of them are from
        /// before a change.
        func runAgain(_ hook: BuiltInHook) {
            guard let question = question(about: hook.id) else { return }
            if question.older.isEmpty { run(hook.id, includingOlder: false) } else { askingAgain = question }
        }

        /// The answer is good for what was asked. If the hook or its failures are
        /// others by now, the question is asked anew. If none of them is older any
        /// more, since the change was taken back, a yes covers those it was about.
        /// Else nothing is run, and the row says so if there are failures to run.
        func runAgain(_ asked: RunAgainQuestion, includingOlder: Bool) {
            guard let now = question(about: asked.hook.id) else { return }
            let isTakenBack = now.older.isEmpty && now.newer.isSubset(of: asked.older.union(asked.newer))
            if now.isAboutTheSame(as: asked) || includingOlder && isTakenBack {
                run(asked.hook.id, includingOlder: includingOlder)
            } else if !now.older.isEmpty {
                nextQuestion = now
                showNextQuestion()
            } else if !now.newer.isEmpty {
                nothingRun[asked.hook.id] = now.newer
            }
        }

        /// Once some are on their way, the row may no longer say that nothing was run.
        private func run(_ id: BuiltInHook.ID, includingOlder: Bool) {
            let before = dispatcher.status(of: id).failures.count
            dispatcher.runAgain(id, includingOlder: includingOlder)
            if dispatcher.status(of: id).failures.count < before { nothingRun[id] = nil }
        }

        /// The alert for this question is gone, whatever was answered. The next one
        /// may be open already.
        func closeQuestion(_ asked: RunAgainQuestion) {
            if askingAgain?.id == asked.id { askingAgain = nil }
            showNextQuestion()
        }

        /// SwiftUI may close the alert before or after it reports the answer. So this
        /// is called for both, and does something at the later one.
        private func showNextQuestion() {
            guard askingAgain == nil, let question = nextQuestion else { return }
            nextQuestion = nil
            Task { askingAgain = question }
        }

        /// Whether the row says so: until some are run, while one of those failures is
        /// still there.
        func saysNothingRun(_ hook: BuiltInHook) -> Bool {
            guard let late = nothingRun[hook.id] else { return false }
            return dispatcher.status(of: hook.id).failures.contains { late.contains($0.id) }
        }

        private func question(about id: BuiltInHook.ID) -> RunAgainQuestion? {
            guard let hook = settings.builtInHooks.hooks.first(where: { $0.id == id }) else { return nil }
            let failures = dispatcher.status(of: id).failures.filter { hook.accepts($0.eventName) }
            func ids(older: Bool) -> Set<UUID> {
                Set(failures.filter { $0.isFromBeforeChange == older }.map(\.id))
            }
            return RunAgainQuestion(hook: hook, older: ids(older: true), newer: ids(older: false))
        }

        // MARK: - Programs of the user's own

        /// Asks for a program, then for the user's consent. Nothing is added here.
        @discardableResult
        func pick() -> Task<Void, Never>? {
            guard !isPicking else { return nil }
            isPicking = true
            return Task {
                let picked = await choose()
                isPicking = false
                if let picked { consider(picked.path) }
            }
        }

        /// The ready-made hook on the list whose script has the name of this file.
        func readyMade(at path: String) -> BuiltInHookKind? {
            settings.builtInHooks.hooks.map(\.settings.kind).first { BuiltInHookText.scriptName($0) == HookPath.name(of: path) }
        }

        /// Whether the box that lets a hook suggest names shows a check. It does
        /// while the user is asked, so that a No visibly takes it back.
        func showsNamesAllowed(_ hook: HookConfiguration) -> Bool {
            hook.suggestsNames || namesCandidate?.id == hook.id
        }

        /// Setting the box asks first, clearing it does not.
        func setSuggestsNames(_ hook: HookConfiguration, _ wanted: Bool) {
            if wanted { namesCandidate = hook } else { settings.setHook(hook.id, suggestsNames: false) }
        }

        /// The other hook that has the box and is on, for which this one's is locked.
        func otherSuggestingNames(than hook: HookConfiguration) -> HookConfiguration? {
            settings.hooks.suggestingNames.flatMap { $0.id == hook.id ? nil : $0 }
        }

        private func consider(_ path: String) {
            let name = HookPath.name(of: path)
            if settings.hasHook(at: path) {
                refusal = Refusal(name: name, reason: "It is on the list already.")
            } else if let problem = HookFileProblem.check(path) {
                refusal = Refusal(name: name, reason: "It would not be started: \(problem.summary).")
            } else {
                candidate = path
            }
        }
    }

    /// The settings of the panel that picks a hook, apart from the panel so
    /// that a test can check them: one cannot be made in a test process.
    @MainActor
    protocol HookPanelSettings: AnyObject {
        var canChooseFiles: Bool { get set }
        var canChooseDirectories: Bool { get set }
        var canCreateDirectories: Bool { get set }
        var allowsMultipleSelection: Bool { get set }
        var resolvesAliases: Bool { get set }
    }

    extension NSOpenPanel: HookPanelSettings {}

    @MainActor
    enum HookFilePanel {
        static func configure(_ panel: some HookPanelSettings) {
            panel.canChooseFiles = true
            panel.canChooseDirectories = false
            panel.allowsMultipleSelection = false
            // A link stays the link, so that a program a package manager
            // installed as one still runs after an upgrade.
            panel.resolvesAliases = false
        }

        static func configureForFolder(_ panel: some HookPanelSettings) {
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = true
            panel.allowsMultipleSelection = false
        }

        static func choose() async -> URL? {
            let panel = NSOpenPanel()
            configure(panel)
            panel.title = "Add Hook"
            panel.message = "Select the program or script to start."
            return await show(panel)
        }

        static func chooseFolder() async -> URL? {
            let panel = NSOpenPanel()
            configureForFolder(panel)
            panel.message = "Select the folder the notes go into."
            return await show(panel)
        }

        /// Shown with `begin`, not `runModal`, for the reason
        /// `SystemCombinedRecordingExportPanels` gives.
        private static func show(_ panel: NSOpenPanel) async -> URL? {
            panel.prompt = "Select"
            let response = await withCheckedContinuation { continuation in
                panel.begin { continuation.resume(returning: $0) }
            }
            return response == .OK ? panel.url : nil
        }
    }
#endif
