import Foundation

/// One setting a search found.
package struct SettingsSearchHit: Equatable, Identifiable {
    package let setting: SettingID
    /// What has to be changed before the setting's row is there and enabled;
    /// nil when it is.
    package let remedy: SettingRemedy?

    package var id: SettingID {
        setting
    }

    /// The row choosing the hit leads to: the setting's own, or while that is
    /// not shown or disabled, the one that changes that.
    package var destination: SettingID {
        remedy?.setting ?? setting
    }
}

/// The hits of one pane.
package struct SettingsSearchGroup: Equatable, Identifiable {
    package let tab: SettingsTab
    package let hits: [SettingsSearchHit]

    package var id: SettingsTab {
        tab
    }
}

/// Search over the catalog (`SettingID`), so a setting can be found as soon as
/// it exists. No pane is built for it: some read the Keychain or the network.
package enum SettingsSearch {
    /// The settings in which every word of `query` begins a word, best match
    /// first: in the name, then in the search words, then in the names of the
    /// group, section and pane. The pane with the best matches comes first.
    /// Settings whose row is not there or disabled come last, and those nothing
    /// in Settings would bring are left out.
    package static func groups(for query: String, meets: (SettingRequirement) -> Bool) -> [SettingsSearchGroup] {
        let tokens = words(query)
        guard !tokens.isEmpty else { return [] }
        // The catalog's order decides among equals.
        let ranked = index.compactMap { entry -> (rank: Int, hit: SettingsSearchHit)? in
            guard let rank = entry.rank(of: tokens) else { return nil }
            guard let unmet = entry.setting.entry.requirements.first(where: { !meets($0) }) else {
                return (rank, SettingsSearchHit(setting: entry.setting, remedy: nil))
            }
            return unmet.remedy.map { (rank + unavailable, SettingsSearchHit(setting: entry.setting, remedy: $0)) }
        }
        return SettingsTab.allCases.compactMap { tab -> (best: Int, count: Int, group: SettingsSearchGroup)? in
            let hits = ranked.filter { $0.hit.setting.tab == tab }.enumerated()
                .sorted { ($0.element.rank, $0.offset) < ($1.element.rank, $1.offset) }.map(\.element)
            guard let best = hits.first?.rank else { return nil }
            return (best, hits.filter { $0.rank == best }.count, SettingsSearchGroup(tab: tab, hits: hits.map(\.hit)))
        }
        .enumerated()
        .sorted { ($0.element.best, -$0.element.count, $0.offset) < ($1.element.best, -$1.element.count, $1.offset) }
        .map(\.element.group)
    }

    /// Added to the rank of a hit that cannot be changed now, so it follows all others.
    private static let unavailable = 10

    private struct IndexEntry {
        let setting: SettingID
        /// The row's label and the name in the results.
        let names: [[String]]
        /// Words by how much a match in them says, most first.
        let fields: [[String]]

        /// The weakest field any token needs, nil when one is in none. A name
        /// the query begins with comes before one that has it further on.
        func rank(of tokens: [String]) -> Int? {
            if names.contains(where: { $0.count >= tokens.count && zip(tokens, $0).allSatisfy { $1.hasPrefix($0) } }) { return -1 }
            var weakest = 0
            for token in tokens {
                guard let field = fields.firstIndex(where: { $0.contains { $0.hasPrefix(token) } }) else { return nil }
                weakest = max(weakest, field)
            }
            return weakest
        }
    }

    private static let index = SettingID.allCases.map { setting in
        let entry = setting.entry
        let names = [setting.name, setting.standaloneName].map(words)
        return IndexEntry(setting: setting, names: names, fields: [
            names.flatMap(\.self),
            setting.searchWords.flatMap(words),
            words([entry.fold?.title, entry.section.title, setting.tab.label].compactMap(\.self).joined(separator: " ")),
        ])
    }

    private static func words(_ text: String) -> [String] {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
    }
}
