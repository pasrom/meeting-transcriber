#if !APPSTORE
    import Automation
    import Core
    import SwiftUI

    /// Settings → Integrations → Hooks: the ready-made hooks and the programs the
    /// app starts, what each is started for, and what failed.
    ///
    /// The app's only place where a hook is added, changed or switched on. File names
    /// and what a program wrote are other people's text and are shown as they
    /// are (`Text(verbatim:)`), never as Markdown.
    struct HooksSettingsSection: View {
        static let documentation = URL(string: "https://github.com/pasrom/meeting-transcriber/blob/main/docs/hooks.md")!

        @Bindable var model: HooksSettingsModel

        var body: some View {
            Section(.hooks, help: SettingsHelp.hooks) {
                if isEmpty {
                    Text(BuiltInHookText.emptyList)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                ForEach(Array(model.settings.builtInHooks.hooks.enumerated()), id: \.element.id) { index, hook in
                    BuiltInHookRows(model: model, hook: hook, index: index)
                }
                ForEach(Array(model.settings.builtInHooks.unreadable.enumerated()), id: \.offset) { index, entry in
                    UnreadableHookRow(entry: entry, index: index) { model.settings.removeUnreadableBuiltInHook(entry) }
                }
                ForEach(Array(model.settings.hooks.enumerated()), id: \.element.id) { index, hook in
                    HookRows(model: model, hook: hook, index: index)
                }
                addRow
            }
        }

        private var isEmpty: Bool {
            model.settings.builtInHooks.hooks.isEmpty && model.settings.builtInHooks.unreadable.isEmpty && model.settings.hooks.isEmpty
        }

        private var addMenu: some View {
            Menu(SettingID.hooks.name) {
                ForEach(BuiltInHookKind.allCases, id: \.self) { kind in
                    Button("\(BuiltInHookText.title(kind))\u{2026}") { model.add(kind) }
                        .accessibilityIdentifier(A11yID.hookAddItem(kind.rawValue))
                }
                Divider()
                Button("Your Own Program\u{2026}") { model.pick() }
                    .disabled(model.isPicking)
                    .accessibilityIdentifier(A11yID.hookAddOwnItem)
            }
            .fixedSize()
            // A menu in a form keeps this much free at its left, inside its bounds.
            .padding(.leading, -12)
            .accessibilityIdentifier(SettingID.hooks.id)
            .settingRow(.hooks)
        }

        private var addRow: some View {
            HStack {
                addMenu
                Spacer()
                Link("How to Write a Hook", destination: Self.documentation)
                    .font(.caption)
                    .accessibilityIdentifier(A11yID.hookDocumentationLink)
            }
            .alert(
                model.candidate.map { HookConsentText.title(HookPath.name(of: $0)) } ?? "",
                isPresented: isPresented(\.candidate),
                presenting: model.candidate,
            ) { path in
                Button("Add Hook") { model.settings.addHook(at: path) }
                Button("Cancel", role: .cancel) {}
                    .keyboardShortcut(.defaultAction)
            } message: { path in
                Text(verbatim: HookConsentText.message(path: path, readyMade: model.readyMade(at: path)))
            }
            .background {
                // One view holds one alert.
                Color.clear.alert(
                    model.refusal.map { "\u{201C}\($0.name)\u{201D} cannot be added" } ?? "",
                    isPresented: isPresented(\.refusal),
                    presenting: model.refusal,
                ) { _ in
                    Button("OK") {}
                } message: { refusal in
                    Text(verbatim: refusal.reason)
                }
            }
            .background {
                Color.clear.alert(
                    model.namesCandidate.map { HookConsentText.namesTitle($0.name) } ?? "",
                    isPresented: isPresented(\.namesCandidate),
                    presenting: model.namesCandidate,
                ) { hook in
                    Button("Allow") { model.settings.setHook(hook.id, suggestsNames: true) }
                    Button("Cancel", role: .cancel) {}
                        .keyboardShortcut(.defaultAction)
                } message: { _ in
                    Text(HookConsentText.names)
                }
            }
            .sheet(item: Binding { model.form } set: { if $0 == nil { model.closeForm() } }) { form in
                BuiltInHookFormView(form: form, save: { model.save(form) }, close: model.closeForm)
            }
            .sheet(item: $model.details) { hook in
                HookFailuresView(
                    name: hook.name, failures: model.dispatcher.status(of: hook.id).failures,
                    question: model.questions.lastFailure(of: hook.id),
                ) {
                    model.details = nil
                }
            }
        }

        private func isPresented(_ value: ReferenceWritableKeyPath<HooksSettingsModel, (some Any)?>) -> Binding<Bool> {
            Binding(
                get: { model[keyPath: value] != nil },
                set: { if !$0 { model[keyPath: value] = nil } },
            )
        }
    }

    /// One hook: its switch, a box per event, and how it is doing.
    private struct HookRows: View {
        let model: HooksSettingsModel
        let hook: HookConfiguration
        let index: Int

        var body: some View {
            let status = model.dispatcher.status(of: hook.id)
            let question = model.questions.lastFailure(of: hook.id)
            VStack(alignment: .leading, spacing: 6) {
                Toggle(isOn: Binding(
                    get: { hook.isEnabled },
                    set: { model.settings.setHook(hook.id, enabled: $0) },
                )) {
                    // The path only in the tooltip: `/ui/tree` and
                    // `/screenshot` show what is in this window.
                    HStack(spacing: 6) {
                        Text(verbatim: hook.name)
                            .help(Text(verbatim: hook.path))
                        HookTag("Your own program")
                    }
                }
                .accessibilityLabel(hook.name)
                .accessibilityIdentifier(A11yID.hookToggle(index))

                ForEach(HookPayload.Event.allCases, id: \.self) { event in
                    Toggle(HookStatusText.label(event), isOn: Binding(
                        get: { hook.events.contains(event.rawValue) },
                        set: { model.settings.setHook(hook.id, gets: event.rawValue, $0) },
                    ))
                    .toggleStyle(.checkbox)
                    .disabled(!hook.isEnabled)
                    .accessibilityLabel(HookStatusText.spoken(HookStatusText.label(event), hook.name))
                    .accessibilityIdentifier(A11yID.hookEventToggle(index, event.rawValue))
                }

                names(question)

                if let line = HookStatusText.line(hook, status) {
                    Text(verbatim: line)
                        .font(.caption)
                        .foregroundStyle(status.failures.isEmpty ? Color.secondary : Color.red)
                        .accessibilityIdentifier(A11yID.hookStatus(index))
                }

                buttons(status, question)
            }
        }

        /// Its own box: what it allows is more than an event, and only one hook at a
        /// time can have it.
        @ViewBuilder
        private func names(_ failure: HookNameQuestions.Failure?) -> some View {
            let other = model.otherSuggestingNames(than: hook)
            Toggle(HookStatusText.namesLabel, isOn: Binding(
                get: { model.showsNamesAllowed(hook) },
                set: { model.setSuggestsNames(hook, $0) },
            ))
            .toggleStyle(.checkbox)
            // It can always be cleared.
            .disabled(!hook.suggestsNames && (!hook.isEnabled || other != nil))
            .accessibilityLabel(HookStatusText.spoken(HookStatusText.namesLabel, hook.name))
            .accessibilityIdentifier(A11yID.hookNamesToggle(index))
            if let line = HookStatusText.namesLine(hook, other: other, failure: failure) {
                Text(verbatim: line)
                    .font(.caption)
                    .foregroundStyle(failure == nil ? Color.secondary : Color.red)
                    .accessibilityIdentifier(A11yID.hookNamesStatus(index))
            }
        }

        private func buttons(_ status: HookDispatcher.Status, _ question: HookNameQuestions.Failure?) -> some View {
            HStack {
                if !status.failures.isEmpty {
                    Button("Run Again") { model.dispatcher.runAgain(hook.id) }
                        .accessibilityLabel(HookStatusText.spoken("Run Again", hook.name))
                        .disabled(!status.failures.contains { hook.accepts($0.eventName) })
                        .accessibilityIdentifier(A11yID.hookRunAgainButton(index))
                }
                if !status.failures.isEmpty || question != nil {
                    Button("Show Details\u{2026}") { model.details = .init(id: hook.id, name: hook.name) }
                        .accessibilityLabel(HookStatusText.spoken("Show Details\u{2026}", hook.name))
                        .accessibilityIdentifier(A11yID.hookDetailsButton(index))
                }
                if !status.failures.isEmpty || status.notDelivered > 0 || question != nil {
                    Button("Clear") {
                        model.dispatcher.clearFailures(hook.id)
                        model.questions.clearFailure(of: hook.id)
                    }
                    .accessibilityLabel(HookStatusText.spoken("Clear", hook.name))
                    .accessibilityIdentifier(A11yID.hookClearButton(index))
                }
                Spacer()
                Button("Remove") { model.settings.removeHook(hook.id) }
                    .accessibilityLabel(HookStatusText.spoken("Remove", hook.name))
                    .accessibilityIdentifier(A11yID.hookRemoveButton(index))
            }
            .controlSize(.small)
        }
    }

    /// The failed runs of one hook, the latest first, with the end of what each
    /// wrote to standard error.
    struct HookFailuresView: View {
        let name: String
        let failures: [HookDispatcher.Failure]
        /// The last question for speaker names that failed.
        var question: HookNameQuestions.Failure?
        let close: () -> Void

        var body: some View {
            VStack(alignment: .leading, spacing: 12) {
                Text(verbatim: name)
                    .font(.headline)
                Text("Failed runs since the app was started. The list is gone when the app quits.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if let question {
                            HookFailureEntry(title: HookStatusText.namesFailure, endedAt: question.endedAt, run: question.run)
                        }
                        ForEach(failures.reversed()) { failure in
                            HookFailureEntry(title: failure.eventName, endedAt: failure.endedAt, run: failure.run)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack {
                    Spacer()
                    Button("Close", action: close)
                        .keyboardShortcut(.cancelAction)
                }
            }
            .padding()
            .frame(width: 560, height: 400)
        }
    }

    struct HookFailureEntry: View {
        let title: String
        let endedAt: Date
        let run: HookRun

        var body: some View {
            let output = run.errorOutput
            let time = endedAt.formatted(date: .abbreviated, time: .standard)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: "\(time), \(title): \(run.outcome.summary)")
                Text(verbatim: output.isEmpty ? "It wrote nothing to standard error." : output)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
    }
#endif
