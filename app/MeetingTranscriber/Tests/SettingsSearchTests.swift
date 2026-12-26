@testable import Core
import XCTest

/// What the search field of the Settings window finds, over the catalog alone.
final class SettingsSearchTests: XCTestCase {
    private func hits(_ query: String, unmet: Set<SettingRequirement> = []) -> [SettingsSearchHit] {
        SettingsSearch.groups(for: query) { !unmet.contains($0) }.flatMap(\.hits)
    }

    /// The label is what a text, a screenshot or a colleague names it by.
    func testEverySettingIsFoundByItsNameAndByEachOfItsSearchWords() {
        for setting in SettingID.allCases {
            for query in [setting.name] + setting.searchWords {
                XCTAssertTrue(hits(query).contains { $0.setting == setting }, "\(setting) by \"\(query)\"")
            }
        }
    }

    /// The names in the results must not push a statistic ahead of the pane.
    func testSpeakLeadsToTheSpeakersPane() {
        XCTAssertEqual(SettingsSearch.groups(for: "speak") { _ in true }.first?.tab, .speakers)
    }

    #if !APPSTORE
        func testHooksAreFoundByWhatTheyAreFor() {
            for query in ["hooks", "webhook", "script", "program after meeting"] {
                XCTAssertTrue(hits(query).contains { $0.setting == .hooks }, query)
            }
            XCTAssertEqual(SettingID.hooks.standaloneName, "Hooks")
        }
    #endif

    func testCommonPhrasesLeadToTheirSetting() {
        for query in ["recording folder", "automatic recording", "auto record"] {
            XCTAssertEqual(hits(query).first?.setting, query == "recording folder" ? .outputFolder : .askBeforeRecordingApps, query)
        }
        for query in ["automatic recording", "auto record"] {
            XCTAssertTrue(hits(query).contains { $0.setting == .autoWatch }, query)
        }
    }

    /// In a list of results the section is a line of small print, so two of the
    /// same name are a guess, and so is one that goes on from the row above.
    func testEveryResultHasANameOfItsOwn() {
        let names = SettingID.allCases.map(\.standaloneName)
        XCTAssertEqual(Dictionary(grouping: names, by: \.self).filter { $1.count > 1 }.keys.sorted(), [])
        XCTAssertEqual(names.filter { $0.hasPrefix("Or ") }, [])
        let sharedLabels = Dictionary(grouping: SettingID.allCases, by: \.name).filter { $1.count > 1 }.keys
        XCTAssertGreaterThan(sharedLabels.count, 1)
        XCTAssertEqual(Set(names).intersection(sharedLabels), [])
        for setting in SettingID.allCases {
            XCTAssertTrue(hits(setting.standaloneName).contains { $0.setting == setting }, "\(setting)")
        }
    }

    func testAWordIsFoundFromItsBeginningWhateverItsCaseAndAccents() {
        for query in ["CLUST", "clu thr", "  thr   clu ", "Clüster"] {
            XCTAssertEqual(hits(query).first?.setting, .clusterThreshold, query)
        }
        XCTAssertEqual(hits("luster").map(\.setting), [])
        XCTAssertEqual(hits("cluster nonsense").map(\.setting), [])
    }

    func testNothingTypedFindsNothing() {
        for query in ["", "   ", "…"] {
            XCTAssertEqual(SettingsSearch.groups(for: query) { _ in true }, [], query)
        }
    }

    /// "Font" is the caption font's name and only a search word of the size.
    func testANameCountsMoreThanASearchWordAndThatMoreThanThePane() throws {
        let font = hits("font").map(\.setting)
        XCTAssertEqual(font.first, .captionFont)
        XCTAssertTrue(font.contains(.captionSize))

        let speakers = hits("speakers").map(\.setting)
        let byName = try XCTUnwrap(speakers.firstIndex(of: .minSpeakers))
        let byPane = try XCTUnwrap(speakers.firstIndex(of: .micName))
        XCTAssertLessThan(byName, byPane)
    }

    func testAGroupsTitleFindsWhatIsInIt() {
        let found = Set(hits("authentication sampling").map(\.setting))
        XCTAssertTrue(found.isSuperset(of: SettingsFold.connectionOptions.settings))
    }

    func testHitsAreGroupedByPaneBestPaneFirst() {
        let groups = SettingsSearch.groups(for: "microphone") { _ in true }
        // The permission of that name is in General, which is first in the sidebar.
        XCTAssertEqual(groups.first?.tab, .audio)
        XCTAssertEqual(groups.first?.hits.first?.setting, .microphone)
        XCTAssertEqual(Set(groups.map(\.tab)).count, groups.count)
        for group in groups {
            XCTAssertFalse(group.hits.isEmpty)
            XCTAssertTrue(group.hits.allSatisfy { $0.setting.tab == group.tab })
        }
    }

    func testASettingNotShownNowComesLastAndLeadsToWhatBringsIt() throws {
        let found = hits("model", unmet: [.engine(.whisperKit), .engine(.cohere)])
        let whisperKit = try XCTUnwrap(found.first { $0.setting == .whisperKitModel })
        XCTAssertEqual(whisperKit.destination, .transcriptionEngine)
        XCTAssertEqual(whisperKit.remedy?.text, "Needs Engine: \(TranscriptionEngineSetting.whisperKit.label)")

        let parakeet = try XCTUnwrap(found.first { $0.setting == .parakeetModel })
        XCTAssertNil(parakeet.remedy)
        XCTAssertEqual(parakeet.destination, .parakeetModel)
        let inPane = found.map(\.setting)
        XCTAssertLessThan(try XCTUnwrap(inPane.firstIndex(of: .parakeetModel)), try XCTUnwrap(inPane.firstIndex(of: .whisperKitModel)))
    }

    /// The row is there but grey, and it does not say why.
    func testADisabledSettingLeadsToWhatEnablesIt() throws {
        let found = hits("mute shortcut", unmet: [.microphone])
        XCTAssertEqual(found.first?.setting, .micMuteHotkey)
        XCTAssertEqual(found.first?.destination, .noMicrophone)
        XCTAssertEqual(found.first?.remedy?.text, "Needs \(SettingID.noMicrophone.name): off")

        // The switch that would show the file is disabled too with this engine.
        let file = try XCTUnwrap(hits("vocabulary file", unmet: [.vocabularyEngine, .customVocabulary]).first { $0.setting == .customVocabularyFile })
        XCTAssertEqual(file.destination, .transcriptionEngine)
    }

    /// Nothing the user could switch on would bring the row.
    func testASettingNothingCanBringIsNotFound() {
        XCTAssertEqual(hits("deny list", unmet: [.deniedApps]), [])
        XCTAssertEqual(hits("deny list").map(\.setting), [.consentDeniedApps])
        XCTAssertFalse(hits("old models", unmet: [.leftoverWhisperKitModels]).contains { $0.setting == .leftoverWhisperKitModels })
    }

    /// The remedy of the first unmet need must itself be shown and enabled, so
    /// what it needs has to come earlier in the list.
    func testEveryRemedyIsShownOnceTheNeedsBeforeItHold() {
        for setting in SettingID.allCases {
            let needs = setting.entry.requirements
            for (index, need) in needs.enumerated() {
                guard let remedy = need.remedy else { continue }
                XCTAssertTrue(
                    remedy.setting.entry.requirements.allSatisfy(needs.prefix(index).contains), "\(setting): \(remedy.setting) for \(need)",
                )
                XCTAssertNotEqual(remedy.setting, setting)
            }
        }
    }
}
