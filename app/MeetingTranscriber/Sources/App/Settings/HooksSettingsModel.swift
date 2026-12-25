#if !APPSTORE
    import AppKit
    import Automation
    import Core
    import Observation

    /// What the Hooks section in Settings → Integrations shows and does: picking a
    /// program, asking before it is added, and what became of its runs.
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
        var details: HookConfiguration?
        private(set) var isPicking = false

        @ObservationIgnored private let choose: @MainActor () async -> URL?

        init(
            settings: AppSettings, dispatcher: HookDispatcher,
            choose: @escaping @MainActor () async -> URL? = HookFilePanel.choose,
        ) {
            self.settings = settings
            self.dispatcher = dispatcher
            self.choose = choose
        }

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
            let name = URL(fileURLWithPath: path).lastPathComponent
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

        /// Shown with `begin`, not `runModal`, for the reason
        /// `SystemCombinedRecordingExportPanels` gives.
        static func choose() async -> URL? {
            let panel = NSOpenPanel()
            configure(panel)
            panel.title = "Add Hook"
            panel.message = "Select the program or script to start."
            panel.prompt = "Select"
            let response = await withCheckedContinuation { continuation in
                panel.begin { continuation.resume(returning: $0) }
            }
            return response == .OK ? panel.url : nil
        }
    }
#endif
