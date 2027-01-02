#if !APPSTORE
    import Automation
    import Core
    import SwiftUI

    /// The form of a ready-made hook, a sheet over Settings: its settings, what it
    /// does with them, and a test.
    ///
    /// Address and secret are on screen in this sheet alone. `/ui/tree` leaves
    /// sheets out.
    struct BuiltInHookFormView: View {
        @Bindable var form: BuiltInHookForm
        let save: () -> Void
        let close: () -> Void

        @FocusState private var isTyping: Bool

        private static let labelWidth: CGFloat = 70

        var body: some View {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(BuiltInHookText.title(form.draft.kind)).font(.headline)
                    caption(BuiltInHookText.purpose(form.draft.kind))
                }
                VStack(alignment: .leading, spacing: 0) {
                    Group {
                        if form.draft.kind == .webhook { webhookRows } else { folderRows }
                    }
                    .disabled(form.phase != .editing)
                    notes
                }
                BuiltInHookConsentBox(text: form.consentText, isNew: form.hook != nil && form.needsConsent && form.phase != .reading)
                testRow
                footer
            }
            .padding(20)
            .frame(width: 560)
            .fixedSize(horizontal: false, vertical: true)
            .background { escape }
        }

        // MARK: - Settings

        private var folderRows: some View {
            VStack(alignment: .leading, spacing: 10) {
                row("Folder") {
                    Text(verbatim: folderText)
                        .foregroundStyle(form.draft.folder.isEmpty ? .secondary : .primary)
                        // Whole: the part that is cut could be what tells two folders apart.
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityLabel("Folder")
                        .accessibilityValue(folderText) // or the label takes its place
                        .accessibilityIdentifier(A11yID.hookFormFolder)
                    Button("Choose\u{2026}") { form.chooseFolder() }
                        .disabled(form.isChoosing)
                        .accessibilityIdentifier(A11yID.hookFormChooseButton)
                }
                if form.draft.kind == .copyNotes {
                    row("") { box("Also copy the transcript", $form.draft.includesTranscript, A11yID.hookFormTranscriptToggle) }
                }
            }
        }

        private var folderText: String {
            form.draft.folder.isEmpty ? "None chosen" : AppPaths.abbreviatingHome(in: form.draft.folder)
        }

        private var webhookRows: some View {
            VStack(alignment: .leading, spacing: 10) {
                row("Address") {
                    typed("Address", A11yID.hookFormAddressField) { label in
                        TextField(label, text: $form.draft.destination.url, prompt: Text(verbatim: "https://"))
                    }
                }
                row("Secret") {
                    VStack(alignment: .leading, spacing: 4) {
                        typed("Secret", A11yID.hookFormSecretField) { label in
                            SecureField(label, text: secret, prompt: Text("Optional"))
                        }
                        caption("Sent as \u{201C}Authorization: Bearer\u{201D}. Address and secret are kept in the Keychain. A new address clears the secret.")
                    }
                }
                row("Send") {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(HookPayload.Event.allCases.reversed().filter { form.draft.kind.events.contains($0.rawValue) }, id: \.self) { event in
                            box(HookStatusText.label(event), isOn(event), A11yID.hookFormEventToggle(event.rawValue))
                        }
                    }
                }
                row("Content") {
                    VStack(alignment: .leading, spacing: 6) {
                        box("Include the text of the notes", $form.draft.includesNotes, A11yID.hookFormNotesToggle)
                        box("Include the text of the transcript", $form.draft.includesTranscript, A11yID.hookFormTranscriptToggle)
                        if !form.draft.hasTexts { caption("Texts are only sent when meeting notes are saved.") }
                    }
                    .disabled(!form.draft.hasTexts)
                }
            }
        }

        private var secret: Binding<String> {
            Binding(get: { form.draft.destination.secret ?? "" }, set: { form.draft.destination.secret = $0 })
        }

        private func isOn(_ event: HookPayload.Event) -> Binding<Bool> {
            Binding(
                get: { form.draft.events.contains(event.rawValue) },
                set: { if $0 { form.draft.events.insert(event.rawValue) } else { form.draft.events.remove(event.rawValue) } },
            )
        }

        // MARK: - What to know about them

        private var notes: some View {
            Group {
                if form.isOutdated {
                    note(BuiltInHookText.outdated, .red, A11yID.hookFormOutdated)
                }
                if let problem = form.visibleProblem {
                    note(BuiltInHookText.problem(problem), .red, A11yID.hookFormProblem)
                }
                if form.isAddressMissing, form.draft.destination.url.isEmpty {
                    note(
                        "The Keychain did not give the address of this hook. Enter it again, and the secret if it had one.",
                        .orange,
                        A11yID.hookFormAddressMissing,
                    )
                }
                if form.hasLostSecret {
                    note(
                        "The secret was cleared with the address it belonged to. Enter it again if the new address needs one.",
                        .orange,
                        A11yID.hookFormSecretCleared,
                    )
                }
                if let finding = form.folderFinding {
                    note(BuiltInHookText.note(finding), .orange, A11yID.hookFormFolderNote)
                }
                if let other = form.sharingKind {
                    note(BuiltInHookText.sharesFolder(with: other), .orange, A11yID.hookFormSharedNote)
                }
                if form.isAlsoOwn {
                    note(BuiltInHookText.alsoAdded(form.draft.kind), .orange, A11yID.hookFormOwnNote)
                }
            }
            .padding(.top, 8)
        }

        // MARK: - Test and buttons

        private var testRow: some View {
            VStack(alignment: .leading, spacing: 6) {
                caption(BuiltInHookText.test(form.draft.kind, withSecret: form.draft.target?.secret != nil))
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Button(BuiltInHookText.testButton(form.draft.kind)) { form.sendTest() }
                        .disabled(!form.canTest)
                        .accessibilityIdentifier(A11yID.hookFormTestButton)
                    switch form.test {
                    case .idle:
                        EmptyView()

                    case .running:
                        waiting("Trying it\u{2026}", A11yID.hookFormTestResult)

                    case let .ended(result):
                        Text(verbatim: BuiltInHookText.result(result, form.draft.kind))
                            .font(.caption)
                            .foregroundStyle(result.isSuccess ? Color.green : Color.red)
                            .accessibilityIdentifier(A11yID.hookFormTestResult)
                    }
                }
            }
        }

        private var footer: some View {
            HStack(spacing: 8) {
                switch form.phase {
                case .editing: EmptyView()
                case .reading: waiting("Reading the address from the Keychain. If macOS asks you about it, this waits for your answer.", A11yID.hookFormWaiting)
                case .saving: waiting("Saving. If macOS asks you about the Keychain, this waits for your answer.", A11yID.hookFormWaiting)
                }
                Spacer()
                // Return must not turn a hook on, and in a field it must not throw
                // away what was typed.
                Button(form.phase == .saving && form.hook != nil ? "Close" : "Cancel", action: close)
                    .keyboardShortcut(isTyping ? nil : .defaultAction)
                    .accessibilityIdentifier(A11yID.hookFormCancelButton)
                Button(form.saveLabel, action: save)
                    .disabled(!form.canSave)
                    .accessibilityIdentifier(A11yID.hookFormSaveButton)
            }
        }

        /// Escape closes the form whatever has the focus.
        private var escape: some View {
            Button("Cancel", action: close)
                .keyboardShortcut(.cancelAction)
                .opacity(0)
                .accessibilityHidden(true)
        }

        // MARK: - Pieces

        private func row(_ label: String, @ViewBuilder content: () -> some View) -> some View {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(verbatim: label).frame(width: Self.labelWidth, alignment: .leading)
                content()
            }
        }

        /// A text field in a `row`, which shows its label. The accessibility tree
        /// gets that only when told.
        private func typed(_ label: String, _ identifier: String, field: (String) -> some View) -> some View {
            field(label)
                .labelsHidden()
                .focused($isTyping)
                .accessibilityLabel(label)
                .accessibilityIdentifier(identifier)
        }

        private func box(_ label: String, _ isOn: Binding<Bool>, _ identifier: String) -> some View {
            Toggle(label, isOn: isOn)
                .toggleStyle(.checkbox)
                .accessibilityIdentifier(identifier)
        }

        private func caption(_ text: String) -> some View {
            Text(verbatim: text).font(.caption).foregroundStyle(.secondary)
        }

        private func note(_ text: String, _ color: Color, _ identifier: String) -> some View {
            Label { Text(verbatim: text) } icon: { Image(systemName: "exclamationmark.triangle.fill") }
                .font(.caption)
                .foregroundStyle(color)
                .accessibilityIdentifier(identifier)
        }

        private func waiting(_ text: String, _ identifier: String) -> some View {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                caption(text)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier(identifier)
        }
    }

    /// What the hook does with the settings above it.
    struct BuiltInHookConsentBox: View {
        let text: BuiltInHookConsentText
        /// The user has agreed to something else before.
        let isNew: Bool

        var body: some View {
            VStack(alignment: .leading, spacing: 5) {
                if isNew {
                    Text("This is not what you agreed to before. Read it again before you save.")
                        .foregroundStyle(.orange)
                        .accessibilityIdentifier(A11yID.hookFormConsentAgain)
                }
                Text(verbatim: text.title).fontWeight(.semibold)
                ForEach(text.paragraphs, id: \.self) { Text(verbatim: $0) }
            }
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.accentColor.opacity(0.35)))
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(A11yID.hookFormConsent)
        }
    }

    private extension BuiltInHookTest.Result {
        var isSuccess: Bool {
            if case .worked = self { true } else { false }
        }
    }
#endif
