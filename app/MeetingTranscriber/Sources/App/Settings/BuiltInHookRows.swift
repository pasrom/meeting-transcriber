#if !APPSTORE
    import Automation
    import Core
    import SwiftUI

    /// One ready-made hook in the list. `/ui/tree` and `/screenshot` may show
    /// this window, so there is neither a path nor an address in it, also not in a
    /// tooltip or for VoiceOver.
    struct BuiltInHookRows: View {
        let model: HooksSettingsModel
        let hook: BuiltInHook
        let index: Int

        var body: some View {
            let status = model.dispatcher.status(of: hook.id)
            VStack(alignment: .leading, spacing: 6) {
                Toggle(isOn: Binding(
                    get: { hook.isEnabled && hook.hasConsent },
                    set: { model.settings.setBuiltInHook(hook.id, enabled: $0) },
                )) {
                    HStack(spacing: 6) {
                        Text(BuiltInHookText.title(hook.settings.kind))
                        HookTag("Built in")
                    }
                    Text(verbatim: BuiltInHookText.row(hook))
                }
                // Switching it on is no consent to a text that has changed.
                .disabled(!hook.hasConsent)
                .accessibilityLabel("\(BuiltInHookText.title(hook.settings.kind)), \(BuiltInHookText.row(hook))")
                .accessibilityIdentifier(A11yID.hookBuiltIn(index, .toggle))

                if !hook.hasConsent {
                    line("Paused: what this hook does has changed since you agreed to it. Open Edit to read it and turn it on again.", .orange, .paused)
                }
                saving
                if let text = HookStatusText.line(hook.settings.kind, status) {
                    line(text, status.failures.isEmpty ? .secondary : .red, .status)
                }
                if let last = status.failures.last,
                   let advice = HookFailureReason.advice(for: HookFailureReason.text(last.run, of: hook.settings.kind)) {
                    line(advice, .secondary, .advice)
                }
                if model.saysNothingRun(hook) {
                    line(HookStatusText.nothingRun, .orange, .nothingRun)
                }
                buttons(status)
            }
        }

        @ViewBuilder private var saving: some View {
            if let form = model.unsaved[hook.id] {
                if form.phase == .saving {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        line("Your change is being saved. If macOS asks you about the Keychain, it waits for your answer.", .secondary, .saving)
                    }
                } else if let problem = form.problem {
                    line("\(BuiltInHookText.problem(problem)) Edit still has your change.", .red, .saving)
                }
            }
        }

        private func buttons(_ status: HookDispatcher.Status) -> some View {
            // As it is when this is drawn: the alert that closes is that one.
            let asked = asked
            return HStack {
                if !status.failures.isEmpty {
                    button("Run Again", .runAgain) { model.runAgain(hook) }
                        .disabled(!status.failures.contains { hook.accepts($0.eventName) })
                    button("Show Details\u{2026}", .details) {
                        model.details = .init(id: hook.id, name: BuiltInHookText.title(hook.settings.kind))
                    }
                }
                if !status.failures.isEmpty || status.notDelivered > 0 {
                    button("Clear", .clear) { model.dispatcher.clearFailures(hook.id) }
                }
                button("Edit\u{2026}", .edit) { model.edit(hook) }
                Spacer()
                button("Remove", .remove) { model.remove(hook) }
            }
            .controlSize(.small)
            .alert(HookStatusText.older(asked?.older.count ?? 0), isPresented: Binding(
                get: { asked != nil }, set: { if !$0, let asked { model.closeQuestion(asked) } },
            ), presenting: asked) { asked in
                Button("Run with New Settings") { model.runAgain(asked, includingOlder: true) }
                if !asked.newer.isEmpty {
                    Button("Run Only the Newer Ones") { model.runAgain(asked, includingOlder: false) }
                }
                Button("Cancel", role: .cancel) {}
                    .keyboardShortcut(.defaultAction)
            } message: { _ in
                Text("They failed before you changed this hook. Now they would go where it sends or writes today, with what is turned on today.")
            }
        }

        /// The open question, if it is about this hook.
        private var asked: HooksSettingsModel.RunAgainQuestion? {
            model.askingAgain.flatMap { $0.hook.id == hook.id ? $0 : nil }
        }

        private func button(_ title: String, _ control: A11yID.HookControl, action: @escaping () -> Void) -> some View {
            Button(title, action: action)
                .accessibilityLabel(HookStatusText.spoken(title, BuiltInHookText.spokenName(hook)))
                .accessibilityIdentifier(A11yID.hookBuiltIn(index, control))
        }

        private func line(_ text: String, _ color: Color, _ control: A11yID.HookControl) -> some View {
            Text(verbatim: text)
                .font(.caption)
                .foregroundStyle(color)
                .accessibilityIdentifier(A11yID.hookBuiltIn(index, control))
        }
    }

    /// An entry only another version of the app can read.
    struct UnreadableHookRow: View {
        let entry: BuiltInHookList.Unreadable
        let index: Int
        let remove: () -> Void

        private var name: String {
            entry.name.flatMap(BuiltInHookKind.init(rawValue:)).map(BuiltInHookText.title) ?? "Unknown hook"
        }

        var body: some View {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(name)
                    Text("This version of the app cannot read this entry and does not run it. It is kept for the version that wrote it.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                Spacer()
                Button("Remove", action: remove)
                    .controlSize(.small)
                    .accessibilityLabel(HookStatusText.spoken("Remove", name))
                    .accessibilityIdentifier(A11yID.hookUnreadableRemoveButton(index))
            }
        }
    }

    /// Tells the hooks of the app from those of the user.
    struct HookTag: View {
        let text: String

        init(_ text: String) {
            self.text = text
        }

        var body: some View {
            Text(text)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 5)
                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(.quaternary))
        }
    }
#endif
