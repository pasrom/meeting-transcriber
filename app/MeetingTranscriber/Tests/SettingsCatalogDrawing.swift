import Core
@testable import MeetingTranscriber
import ViewInspector
import XCTest

/// What `SettingsCatalogTests` checks of one situation: everything its panes
/// show, read once and kept as plain values.
///
/// Drawing the panes is nearly all those tests cost, and none of them changes a
/// setting, so they share one reading. Plain values, because the settings,
/// folders and views behind them end with the test that drew them.
@MainActor
struct SettingsCatalogDrawing {
    struct Pane {
        /// A `Section` as it is drawn; no `section` when its header is not the catalog's.
        struct Heading {
            let section: SettingsSection?
            let hasIdentifier: Bool
        }

        let tab: SettingsTab
        let identifiers: [String]
        let disabledIdentifiers: [String]
        let texts: [SettingsSection: Set<String>]
        let controls: [SettingsCatalogPane.Control]
        let headings: [Heading]
        let unlabelledFields: [String]
        let buttonTexts: [String]
        let marks: [SettingID]

        @MainActor
        init(_ pane: SettingsCatalogPane) throws {
            tab = pane.tab
            identifiers = pane.identifiers
            disabledIdentifiers = pane.disabledIdentifiers
            texts = pane.texts
            controls = pane.controls
            headings = pane.sectionViews.map { section in
                Heading(
                    section: SettingsCatalogPane.section(of: section),
                    hasIdentifier: (try? section.accessibilityIdentifier()) != nil,
                )
            }
            unlabelledFields = pane.unlabelledFields
            buttonTexts = pane.buttonTexts
            marks = try pane.root.findAll(SettingRowMark.self).map { try $0.actualView().setting }
        }
    }

    let name: String
    /// Every pane with its groups open, and the parts drawn besides.
    let panes: [Pane]
    /// The identifiers in the window with every group closed.
    let shownWhenClosed: Set<String>
    /// Of the catalog's needs, those that hold here.
    private let met: Set<SettingRequirement>
    /// Of the catalog's needs, those the search takes to hold here.
    private let metForTheSearch: Set<SettingRequirement>

    func meets(_ need: SettingRequirement) -> Bool {
        met.contains(need)
    }

    func searchMeets(_ need: SettingRequirement) -> Bool {
        metForTheSearch.contains(need)
    }

    private init(_ situation: SettingsCatalogSituation) throws {
        name = situation.name
        panes = try situation.panes.map(Pane.init)
        shownWhenClosed = try Set(situation.panes(SettingsNavigator()).flatMap(\.identifiers))
        let needs = Set(SettingID.allCases.flatMap(\.entry.requirements))
        met = needs.filter(situation.meets)
        metForTheSearch = needs.filter(SettingConditions(
            settings: situation.settings, hasLeftoverWhisperKitModels: situation.leftoverModels != nil,
        ) { situation.notion.isNotionConnected }.meets)
    }

    private static var drawn: [Self] = []

    /// Every situation, drawn by the first test that asks. One that fails to
    /// draw is not kept, so each test after it reports the failure too.
    static func all(_ testCase: XCTestCase) async throws -> [Self] {
        if drawn.isEmpty { drawn = try await SettingsCatalogSituation.all(testCase).map(Self.init) }
        return drawn
    }
}
