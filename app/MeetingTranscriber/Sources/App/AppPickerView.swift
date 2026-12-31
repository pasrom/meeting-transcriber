import AppKit
import SwiftUI

/// A running GUI application that can be selected for recording.
struct RunningApp: Identifiable, Hashable {
    let id: pid_t
    let name: String
    let bundleIdentifier: String?
    let icon: NSImage?
}

/// Keeps the picker's selection pinned to the same running process across
/// refreshes (matched by PID, bundle identifier, and name so fresh `NSImage`
/// icons do not drop a live selection and recycled PIDs do not match an
/// unrelated process). If that process exits — even if another copy or a
/// relaunched instance of the same bundle is running — the selection is
/// cleared so the user picks the new process explicitly.
enum AppPickerSelection {
    static func resolve(_ selected: RunningApp?, against fresh: [RunningApp]) -> RunningApp? {
        guard let selected else { return nil }
        return fresh.first { candidate in
            candidate.id == selected.id
                && candidate.bundleIdentifier == selected.bundleIdentifier
                && candidate.name == selected.name
        }
    }
}

/// Holds the picker's running-app list and selection so refreshes update both
/// together and callers (menu reopen, workspace notifications, Start) share
/// one source of truth.
@Observable
@MainActor
final class AppPickerState {
    private let appsProvider: any RunningAppsProvider
    private(set) var apps: [RunningApp] = []
    private(set) var selectedAppUnavailable = false
    var selectedApp: RunningApp? {
        didSet {
            if selectedApp != nil {
                selectedAppUnavailable = false
            }
        }
    }

    init(appsProvider: any RunningAppsProvider) {
        self.appsProvider = appsProvider
    }

    func refresh() {
        let fresh = appsProvider.runningApps()
        apps = fresh
        selectedApp = AppPickerSelection.resolve(selectedApp, against: fresh)
    }

    /// Refreshes the list for a fresh window presentation and clears any
    /// previous failed-start explanation.
    func prepareForOpen() {
        selectedAppUnavailable = false
        refresh()
    }

    /// Re-reads the workspace right before starting so a process that exited
    /// before its workspace notification arrived cannot send a dead PID to the
    /// recorder. When the selected process is gone, marks
    /// `selectedAppUnavailable` so the picker explains why Start did not start.
    func resolveForStart() -> RunningApp? {
        let hadSelection = selectedApp != nil
        refresh()
        if let selectedApp {
            selectedAppUnavailable = false
            return selectedApp
        }
        if hadSelection {
            selectedAppUnavailable = true
        }
        return nil
    }
}

/// Provides the list of running apps. Protocol for testability.
protocol RunningAppsProvider {
    @MainActor
    func runningApps() -> [RunningApp]
}

/// Production provider that reads from NSWorkspace.
struct SystemRunningAppsProvider: RunningAppsProvider {
    @MainActor
    func runningApps() -> [RunningApp] {
        NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular }
            .compactMap { app -> RunningApp? in
                guard let name = app.localizedName, !name.isEmpty else { return nil }
                return RunningApp(
                    id: app.processIdentifier,
                    name: name,
                    bundleIdentifier: app.bundleIdentifier,
                    icon: app.icon,
                )
            }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}

/// View that lets the user pick a running app and start recording it.
@MainActor
struct AppPickerView: View {
    @Bindable var state: AppPickerState
    /// Whether a manual start would be refused right now. Pass the controller's
    /// wide predicate, not `AppState.isManualRecording`; see
    /// `AppPickerStartState.resolve`. Deliberately has no default: a default
    /// would let the wiring at the call site be deleted with every test green.
    let startWouldBeRefused: Bool
    let onStartRecording: (pid_t, String, String) -> Void
    let onCancel: () -> Void

    @State private var meetingTitle: String = ""

    /// Bound in one place rather than inline in `body`, which keeps the button's
    /// two modifiers cheap to type-check.
    private var startState: AppPickerStartState {
        .resolve(
            hasSelection: state.selectedApp != nil,
            startWouldBeRefused: startWouldBeRefused,
            selectedAppUnavailable: state.selectedAppUnavailable,
        )
    }

    var body: some View {
        // swiftlint:disable:next closure_body_length
        VStack(spacing: 0) {
            // Header
            HStack {
                Text("Record App")
                    .font(.headline)
                Spacer()
                Button {
                    state.refresh()
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                        .labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
            }
            .padding()

            Divider()

            // App list
            List(state.apps, selection: $state.selectedApp) { app in
                HStack(spacing: 8) {
                    if let icon = app.icon {
                        Image(nsImage: icon)
                            .resizable()
                            .frame(width: 20, height: 20)
                    } else {
                        Image(systemName: "app.fill")
                            .frame(width: 20, height: 20)
                    }
                    Text(app.name)
                    Spacer()
                    Text("PID \(app.id)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .tag(app)
            }
            .frame(minHeight: 200)

            Divider()

            // Title + actions
            VStack(spacing: 12) {
                TextField("Meeting title (optional)", text: $meetingTitle)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Meeting title")

                if let explanation = startState.explanation {
                    Text(explanation)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

                HStack {
                    Button("Cancel") {
                        onCancel()
                    }
                    .keyboardShortcut(.cancelAction)

                    Spacer()

                    Button("Start Recording") {
                        guard let app = state.resolveForStart() else { return }
                        // Passed as typed, blank included: the watch loop names
                        // an untitled recording after the app and keeps that
                        // name out of the meeting-notes prompt.
                        onStartRecording(app.id, app.name, meetingTitle)
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!startState.allowsStart)
                }
            }
            .padding()
        }
        .frame(width: 400, height: 400)
        .onAppear {
            state.refresh()
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didLaunchApplicationNotification)) { _ in
            state.refresh()
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didTerminateApplicationNotification)) { _ in
            state.refresh()
        }
    }
}
