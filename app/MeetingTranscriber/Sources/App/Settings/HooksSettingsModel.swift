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
        /// The picked path the confirmation asks about; nil while it is closed.
        var candidate: String?
        var refusal: Refusal?
        /// The hook whose failures are shown; nil while they are closed.
        var details: Details?
        /// The open form of a ready-made hook.
        private(set) var form: BuiltInHookForm?
        /// The forms of changes on their way to the Keychain, and of those that
        /// could not be saved, which `edit` opens again as they were.
        private(set) var unsaved: [BuiltInHook.ID: BuiltInHookForm] = [:]
        private(set) var isPicking = false

        @ObservationIgnored private let choose: @MainActor () async -> URL?
        @ObservationIgnored private let formActions: BuiltInHookForm.Actions

        struct Details: Identifiable {
            let id: UUID
            let name: String
        }

        init(
            settings: AppSettings, dispatcher: HookDispatcher, formActions: BuiltInHookForm.Actions? = nil,
            choose: @escaping @MainActor () async -> URL? = HookFilePanel.choose,
        ) {
            self.settings = settings
            self.dispatcher = dispatcher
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
            settings.removeBuiltInHook(hook.id)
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
