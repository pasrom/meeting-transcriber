import AppKit
import Core
import Pipeline
import SwiftUI

/// The welcome window: the few things that decide whether the first meeting
/// gives a good result, and the start of watching, without which there is none.
/// Every setting is the one from Settings, so there is nothing to save.
struct FirstStartView: View {
    @Bindable var settings: AppSettings
    let test: RecordingTest
    var notes: NotesProviderCheck
    var watching: FirstStartWatching
    var openSettings: (SettingsTab) -> Void
    var onDone: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Form {
                welcome
                languageSection
                notesSection
                RecordingTestSection(test: test)
            }
            .formStyle(.grouped)
            Divider()
            FirstStartFooter(settings: settings, watching: watching, onStart: startWatching, onDone: onDone)
        }
        .frame(width: 540)
        .windowAsTallAsContent()
        .onAppear { notes.refresh() }
        // Someone who installs the CLI comes back from another app.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            notes.refresh()
        }
    }

    /// The test first, so that its sound and its microphone are gone before macOS
    /// asks about the start.
    private func startWatching() {
        test.cancel()
        watching.start()
        onDone()
    }

    private var welcome: some View {
        Section {
            HStack(alignment: .top, spacing: 14) {
                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .resizable()
                    .frame(width: 56, height: 56)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 6) {
                    Text("Welcome to Meeting Transcriber")
                        .font(.title2.bold())
                        .accessibilityAddTraits(.isHeader)
                    Text(
                        "It notices calls in your meeting apps, records them, writes down what was said and tells the "
                            + "speakers apart.",
                    )
                    Text(
                        "Recordings and transcription stay on this Mac. Only text can leave it, if you use an online "
                            + "service for your meeting notes.",
                    )
                    .foregroundStyle(.secondary)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var languageSection: some View {
        Section("Language") {
            SpokenLanguagePicker(settings: settings)
            if settings.protocolProvider != .none {
                NotesLanguagePicker(settings: settings)
            }
        }
    }

    private var providers: some View {
        VStack(alignment: .leading, spacing: 4) {
            if settings.protocolProvider == .none, !settings.isStoredProviderUnknown {
                Text("Until you choose a provider, you get the transcript only.")
            }
            #if !APPSTORE
                Text("\(ProtocolProvider.claudeCLI.label): uses your Claude account.")
            #endif
            Text("\(ProtocolProvider.openAICompatible.label): a model on this Mac (such as Ollama) or a service.")
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var notesSection: some View {
        Section("Meeting Notes") {
            NotesProviderPicker(settings: settings)
            providers
            NotesProviderStatus(settings: settings, check: notes) { openSettings(.meetingNotes) }
        }
    }
}

/// Whether the chosen provider can write notes, as far as that can be said
/// without making any.
private struct NotesProviderStatus: View {
    let settings: AppSettings
    let check: NotesProviderCheck
    let openSettings: () -> Void

    var body: some View {
        switch settings.protocolProvider {
        #if !APPSTORE
            case .claudeCLI: claudeStatus
        #endif

        case .openAICompatible:
            caption("Enter the address of the server, choose a model and test the connection in Settings.")
            Button("Open Meeting Notes Settings\u{2026}", action: openSettings)
                .accessibilityIdentifier(A11yID.firstStartNotesSettingsButton)

        case .none:
            #if APPSTORE
                EmptyView()
            #else
                if check.isClaudeInstalled { claudeOffer }
            #endif
        }
    }

    #if !APPSTORE
        /// For whoever has it already: notes in one click.
        private var claudeOffer: some View {
            HStack {
                status("The Claude CLI is installed", good: true)
                Spacer()
                Button("Use Claude CLI") { settings.protocolProvider = .claudeCLI }
                    .accessibilityIdentifier(A11yID.firstStartUseClaudeButton)
            }
        }

        private var claudeStatus: some View {
            VStack(alignment: .leading, spacing: 4) {
                if check.isClaudeInstalled {
                    status("The Claude CLI is installed", good: true)
                    caption("The app cannot check whether you are signed in. Run claude in Terminal to check.")
                } else {
                    status("The Claude CLI was not found in the usual places", good: false)
                    caption("Install it, then run claude once in Terminal to sign in. Until then you get the transcript only.")
                    if let url = URL(string: "https://docs.anthropic.com/en/docs/claude-code") {
                        Link("How to install the Claude CLI", destination: url)
                            .accessibilityIdentifier(A11yID.firstStartClaudeInstallLink)
                    }
                }
            }
        }
    #endif

    private func status(_ text: String, good: Bool) -> some View {
        Label(text, systemImage: good ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
            .foregroundStyle(good ? .green : .orange)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier(A11yID.firstStartNotesStatus)
    }

    private func caption(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
