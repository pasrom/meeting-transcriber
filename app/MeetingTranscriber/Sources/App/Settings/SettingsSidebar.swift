import Core
import SwiftUI

/// The left side of the Settings window: the panes, or while something is typed
/// into the search field above them, the settings it finds.
struct SettingsSidebar: View {
    @Bindable var settings: AppSettings
    @Bindable var search: SettingsSearchState
    let navigator: SettingsNavigator
    /// Whether old WhisperKit models are left to remove, which decides whether
    /// their row is there to be found.
    let hasLeftoverWhisperKitModels: Bool
    /// Speaks through VoiceOver: the focus stays in the field, so it hears
    /// neither what is found nor where the arrow keys go.
    var announce: (String) -> Void = { AccessibilityNotification.Announcement($0).post() }

    var body: some View {
        let groups = groups
        // Not a `Group`: the field would be a new one, without the focus, each
        // time the content below it changes.
        ZStack {
            if !search.isSearching {
                panes
            } else if groups.isEmpty {
                ContentUnavailableView.search(text: search.query)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                results(groups)
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            SettingsSearchField(text: $search.query, focusRequest: search.focusRequest, onKey: handle)
                .padding(.horizontal, 10)
                .padding(.top, 4)
                .padding(.bottom, 8)
        }
        .background(FocusesPaneList(request: search.paneListRequest))
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { notification in
            if notification.closesSettingsWindow { search.close() }
        }
        // Once the typing pauses, not for every letter.
        .task(id: search.query) {
            guard search.isSearching, await (try? Task.sleep(for: .milliseconds(600))) != nil else { return }
            announceResults()
        }
    }

    private var groups: [SettingsSearchGroup] {
        guard search.isSearching else { return [] }
        let conditions = SettingConditions(
            settings: settings, hasLeftoverWhisperKitModels: hasLeftoverWhisperKitModels,
        ) { [navigator, settings] in navigator.isNotionConnected(settings) }
        return SettingsSearch.groups(for: search.query, meets: conditions.meets)
    }

    // MARK: - Panes

    private var panes: some View {
        List(selection: $settings.settingsPane) {
            rows(of: nil)
            ForEach(SettingsGroup.allCases) { group in
                Section(group.title) { rows(of: group) }
            }
        }
    }

    private func rows(of group: SettingsGroup?) -> some View {
        ForEach(SettingsTab.allCases.filter { $0.group == group }) { tab in
            Label(tab.label, systemImage: tab.systemImage)
                .tag(tab)
                .accessibilityIdentifier(A11yID.settingsTab(tab))
        }
    }

    // MARK: - Results

    private func results(_ groups: [SettingsSearchGroup]) -> some View {
        let highlighted = search.highlighted(in: groups)
        return ScrollViewReader { proxy in
            List {
                ForEach(groups) { group in
                    Section(group.tab.label) {
                        ForEach(group.hits) { hit in
                            SettingsSearchResultRow(hit: hit, isHighlighted: hit == highlighted) {
                                search.highlight(hit)
                                open(hit)
                            }
                        }
                    }
                }
            }
            .onChange(of: highlighted) { _, hit in
                if let hit { proxy.scrollTo(hit.id) }
            }
        }
    }

    private func handle(_ key: SettingsSearchField.Key) {
        let groups = groups
        switch key {
        case .up: move(by: -1, in: groups)
        case .down: move(by: 1, in: groups)
        case .open: if let hit = search.highlighted(in: groups) { open(hit) }
        }
    }

    private func move(by rows: Int, in groups: [SettingsSearchGroup]) {
        search.moveHighlight(by: rows, in: groups)
        if let hit = search.highlighted(in: groups) { announce(hit.spoken) }
    }

    /// The query stays, so that the next result is one key away.
    private func open(_ hit: SettingsSearchHit) {
        navigator.reveal(hit.destination, in: settings)
    }

    private func announceResults() {
        let groups = groups
        guard let first = search.highlighted(in: groups) else {
            announce("No settings found")
            return
        }
        let count = groups.reduce(0) { $0 + $1.hits.count }
        announce("\(count) \(count == 1 ? "setting" : "settings") found. \(first.spoken)")
    }
}

private struct SettingsSearchResultRow: View {
    let hit: SettingsSearchHit
    let isHighlighted: Bool
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            VStack(alignment: .leading, spacing: 1) {
                Text(hit.setting.standaloneName)
                if let detail = hit.detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            // A sidebar cuts its rows to one line, and the end is what tells
            // "Needs Engine: Parakeet" from "Needs Engine: Cohere".
            .lineLimit(nil)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 3)
            .padding(.horizontal, 6)
            .background(Color.accentColor.opacity(isHighlighted ? 0.25 : 0), in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(hit.spoken)
        .accessibilityAddTraits(isHighlighted ? .isSelected : [])
        .accessibilityIdentifier(A11yID.settingsSearchResult(hit.setting))
    }
}

private extension SettingsSearchHit {
    /// Where the row is, or what it takes to use it. Nil when the name says it,
    /// or the pane, which is the heading of the results and spoken with each.
    var detail: String? {
        let detail = remedy?.text ?? setting.entry.fold?.title ?? setting.entry.section.title
        return [setting.standaloneName, setting.tab.label].contains(detail) ? nil : detail
    }

    var spoken: String {
        [setting.standaloneName, setting.tab.label, detail].compactMap(\.self).joined(separator: ", ")
    }
}
