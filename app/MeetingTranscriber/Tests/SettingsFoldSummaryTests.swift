@testable import Core
import XCTest

/// What the groups of the Settings window are made of, and what a closed one
/// says about itself.
@MainActor
final class SettingsFoldSummaryTests: XCTestCase {
    /// One change away from the default for every setting in a group that has a value.
    private static let changes: [(setting: SettingID, shown: String, change: (AppSettings) -> Void)] = [
        (.pollInterval, "Check for meetings every: 5 s", { $0.pollInterval = 5 }),
        (.gracePeriod, "Wait before ending a recording: 30 s", { $0.endGrace = 30 }),
        (.silentTrackWatchdog, "On", { $0.silentTrackWatchdogEnabled = true }),
        (.voiceActivityThreshold, "0.70", { $0.vadThreshold = 0.7 }),
        (.terminologyRules, "1 rule", { $0.terminologyRulesText = "Kubernetes => cooper netties" }),
        (.captionSize, "Caption size: Large", { $0.liveCaptionsSize = .large }),
        (.captionColors, "Colors: Yellow on dark", { $0.liveCaptionsTheme = .yellowOnDark }),
        (.captionFont, "Font: Serif", { $0.liveCaptionsFontDesign = .serif }),
        (.captionOpacity, "Background opacity: 80 %", { $0.liveCaptionsBackgroundOpacity = 0.8 }),
        (.captionSpeakerNames, "Show speaker names: off", { $0.liveCaptionsShowsSpeakerNames = false }),
        (.captionEngine, "Show caption engine: off", { $0.liveCaptionsShowsEngine = false }),
        (.minSpeakers, "Minimum speakers: 2", { $0.speakerRange = SpeakerCountRange(min: 2, max: nil) }),
        (.maxSpeakers, "Maximum speakers: 4", { $0.speakerRange = SpeakerCountRange(min: nil, max: 4) }),
        (.clusterThreshold, "Cluster threshold: 0.65", { $0.clusterThreshold = 0.65 }),
        (.warmStartFa, "Warm-start Fa: 0.20", { $0.warmStartFa = 0.2 }),
        (.warmStartFb, "Warm-start Fb: 1.00", { $0.warmStartFb = 1 }),
        (.minSegmentDuration, "Min segment duration: 1.5 s", { $0.minSegmentDurationSeconds = 1.5 }),
        (.excludeOverlap, "Exclude overlap: off", { $0.excludeOverlap = false }),
        (.openAIAuthentication, "Authentication: Custom header, Header name: api-key", { $0.openAIAPIKeyPlacement = .customHeader }),
        (.openAITemperature, "Override temperature: 0.3", { $0.openAITemperature = 0.3 }),
        (.openAITopP, "Override Top P: 0.5", { $0.openAITopP = 0.5 }),
    ]

    func testAFreshInstallHasNothingToSay() throws {
        let settings = try makeIsolatedSettings()
        for fold in SettingsFold.allCases {
            XCTAssertNil(settings.foldSummary(fold), "\(fold)")
        }
    }

    func testAChangeIsNamedByItsGroupAndNoOther() throws {
        for (setting, shown, change) in Self.changes {
            let settings = try makeIsolatedSettings()
            change(settings)
            for fold in SettingsFold.allCases {
                XCTAssertEqual(settings.foldSummary(fold), fold == setting.entry.fold ? shown : nil, "\(setting) in \(fold)")
            }
        }
    }

    /// A setting put into a group later must not vanish without a word.
    func testEveryFoldedSettingWithAValueIsCovered() {
        // Its value shows with the authentication's above; the rest are actions or views.
        let without: Set<SettingID> = [.openAIHeaderName, .compressExistingRecordings, .recognitionStats, .processingStats]
        let folded = Set(SettingsFold.allCases.flatMap(\.settings))
        XCTAssertEqual(folded, without.union(Self.changes.map(\.setting)))
    }

    func testSeveralChangesAreListedInTheOrderOfTheRows() throws {
        let settings = try makeIsolatedSettings()
        settings.liveCaptionsShowsEngine = false
        settings.liveCaptionsTheme = .darkOnLight
        XCTAssertEqual(settings.foldSummary(.captionStyle), "Colors: Dark on light, Show caption engine: off")
    }

    /// A slider counts up from its lower end, so the way back to 0.6 can end at
    /// 0.6000000000000001.
    func testASliderMovedBackToItsDefaultHasChangedNothing() throws {
        let sliders: [(SettingID, (AppSettings) -> Void)] = [
            (.voiceActivityThreshold, { $0.vadThreshold = $0.vadThreshold.nextUp }),
            (.captionOpacity, { $0.liveCaptionsBackgroundOpacity = $0.liveCaptionsBackgroundOpacity.nextUp }),
            (.clusterThreshold, { $0.clusterThreshold = 12 * 0.05 }),
            (.warmStartFa, { $0.warmStartFa = $0.warmStartFa.nextUp }),
            (.warmStartFb, { $0.warmStartFb = $0.warmStartFb.nextDown }),
        ]
        for (setting, change) in sliders {
            let settings = try makeIsolatedSettings()
            change(settings)
            XCTAssertNil(settings.changedValue(of: setting), "\(setting)")
            XCTAssertTrue(settings.diarizerTuningIsAllDefaults, "\(setting): Reset has nothing to do")
        }
    }

    /// A value from outside the slider can round to the default in the row. The
    /// closed group and Reset must agree that it is not the default.
    func testAValueThatRoundsToItsDefaultHasChanged() throws {
        let values: [(SettingID, (AppSettings) -> Void)] = [
            (.clusterThreshold, { $0.clusterThreshold = 0.604 }),
            (.warmStartFa, { $0.warmStartFa = 0.101 }),
            (.warmStartFb, { $0.warmStartFb = 0.796 }),
            (.minSegmentDuration, { $0.minSegmentDurationSeconds = 0.004 }),
        ]
        for (setting, change) in values {
            let settings = try makeIsolatedSettings()
            change(settings)
            XCTAssertNotNil(settings.changedValue(of: setting), "\(setting)")
            XCTAssertFalse(settings.diarizerTuningIsAllDefaults, "\(setting): Reset puts it back")
        }
        let settings = try makeIsolatedSettings()
        settings.vadThreshold += 0.004
        settings.liveCaptionsBackgroundOpacity += 0.004
        XCTAssertNotNil(settings.changedValue(of: .voiceActivityThreshold))
        XCTAssertNotNil(settings.changedValue(of: .captionOpacity))
    }

    /// The header name does nothing while the key goes out as a bearer token.
    func testAnUnusedHeaderNameIsNotMentioned() throws {
        let settings = try makeIsolatedSettings()
        settings.openAIAPIKeyHeaderName = "x-key"
        XCTAssertNil(settings.foldSummary(.connectionOptions))
    }

    func testAGroupStaysWithinOneSection() {
        for fold in SettingsFold.allCases {
            XCTAssertLessThanOrEqual(Set(fold.settings.map(\.entry.section)).count, 1, "\(fold)")
        }
    }
}
