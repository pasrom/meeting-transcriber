import AppKit
import Core
import Detection
import SwiftUI

/// An app on the "Never for this app" list, as the list shows it. The entry is
/// what the detector called the app when it asked: mostly its name, sometimes
/// its bundle ID.
struct NeverRecordedApp {
    let name: String
    /// Nil when no such app is installed; the entry then stands for itself.
    let url: URL?
    let icon: NSImage

    static let applicationFolders = [
        URL(fileURLWithPath: "/Applications"),
        URL(fileURLWithPath: "/System/Applications"),
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications"),
    ]

    init(
        entry: String,
        folders: [URL] = applicationFolders,
        appWithBundleID: (String) -> URL? = { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) },
    ) {
        url = appWithBundleID(entry) ?? Self.app(named: entry, in: folders)
        name = url?.deletingPathExtension().lastPathComponent ?? entry
        icon = url.map { NSWorkspace.shared.icon(forFile: $0.path) } ?? NSWorkspace.shared.icon(for: .application)
    }

    /// Looks in the folders themselves only. A wrong guess costs an icon, so it
    /// is not worth a search of the disk.
    private static func app(named name: String, in folders: [URL]) -> URL? {
        guard !name.isEmpty, !name.contains("/") else { return nil }
        return folders.lazy.map { $0.appendingPathComponent("\(name).app") }
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }
}

/// Looks each entry up once while the pane is open: the lookup asks
/// LaunchServices and the disk, and the pane is redrawn on every change of any
/// setting it shows. Opening the pane again finds an app installed since.
@MainActor
final class NeverRecordedAppLookup {
    private var found: [String: NeverRecordedApp] = [:]
    private let find: (String) -> NeverRecordedApp

    init(find: @escaping (String) -> NeverRecordedApp = { NeverRecordedApp(entry: $0) }) {
        self.find = find
    }

    func app(for entry: String) -> NeverRecordedApp {
        if let app = found[entry] { return app }
        let app = find(entry)
        found[entry] = app
        return app
    }
}

/// Apps the user answered "Never for this app" about.
///
/// Shown whenever the list is non-empty, deliberately NOT gated on the
/// browser toggle. Today only browser meetings ask for consent, but the
/// gate it hangs off is `requiresRecordingConsent`, a general pattern
/// property, and the moment another app adopts it a denial made there would
/// become impossible to undo behind a browser-specific switch. An empty
/// list stays hidden: the only reason to come here is to take back a Never.
///
/// Writes go through `ConsentDenyListStore`, the same path the consent gate
/// uses, so list semantics live in one place instead of two.
struct NeverRecordedAppsSection: View {
    let settings: AppSettings
    @State private var lookup = NeverRecordedAppLookup()

    var body: some View {
        if !settings.consentDeniedApps.isEmpty {
            Section(.neverRecordedApps) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(.consentDeniedApps)
                        // Not on the section: every Remove button in it would report it.
                        .accessibilityIdentifier(A11yID.consentDenyListSection)
                    Text("Remove an app to be asked about it again.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .settingRow(.consentDeniedApps)
                ForEach(Array(settings.consentDeniedApps.enumerated()), id: \.element) { index, entry in
                    let app = lookup.app(for: entry)
                    HStack {
                        Image(nsImage: app.icon)
                            .resizable()
                            .frame(width: 16, height: 16)
                            .accessibilityHidden(true)
                        Text(app.name)
                        Spacer()
                        Button("Remove") {
                            ConsentDenyListStore(settings: settings).revert(entry)
                        }
                        .accessibilityIdentifier(A11yID.consentDeniedAppRemove(index))
                    }
                }
            }
        }
    }
}
