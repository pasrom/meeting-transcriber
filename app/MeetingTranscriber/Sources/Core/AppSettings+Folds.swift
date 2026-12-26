import Foundation

package extension AppSettings {
    /// What a closed group says about itself: the settings in it that differ
    /// from their default, with their values. Nil when none does.
    func foldSummary(_ fold: SettingsFold) -> String? {
        let settings = fold.settings
        let changed = settings.compactMap { setting in changedValue(of: setting).map { (setting.name, $0) } }
        guard !changed.isEmpty else { return nil }
        // The group's name says which setting it is when it is the only one.
        if settings.count == 1 { return changed[0].1 }
        return changed.map { "\($0): \($1)" }.joined(separator: ", ")
    }

    /// The value of a setting in a group when it is not the default. Nil for a
    /// setting outside every group, and for an action, which has no value.
    internal func changedValue(of setting: SettingID) -> String? { // swiftlint:disable:this cyclomatic_complexity
        typealias Tuning = DiarizerTuningDefaults
        let style = LiveCaptionsStyle()
        return switch setting {
        case .pollInterval: Self.shown(pollInterval, unless: Defaults.pollInterval, as: Self.seconds)
        case .gracePeriod: Self.shown(endGrace, unless: Defaults.endGrace, as: Self.seconds)
        case .silentTrackWatchdog: silentTrackWatchdogEnabled ? "On" : nil
        case .voiceActivityThreshold: Self.shown(vadThreshold, unless: Defaults.vadThreshold) { Self.decimal(Double($0)) }
        case .terminologyRules: terminologyRulesSummary
        case .captionSize: Self.shown(liveCaptionsSize, unless: Defaults.captionsSize, as: \.label)
        case .captionColors: Self.shown(liveCaptionsTheme, unless: style.theme, as: \.label)
        case .captionFont: Self.shown(liveCaptionsFontDesign, unless: style.fontDesign, as: \.label)
        case .captionOpacity: Self.shown(liveCaptionsBackgroundOpacity, unless: style.backgroundOpacity, as: Self.percent)
        case .captionSpeakerNames: liveCaptionsShowsSpeakerNames ? nil : "off"
        case .captionEngine: liveCaptionsShowsEngine ? nil : "off"
        case .minSpeakers: speakerRange.min.map(String.init)
        case .maxSpeakers: speakerRange.max.map(String.init)
        case .clusterThreshold: Self.shown(clusterThreshold, unless: Tuning.clusterThreshold, as: Self.decimal)
        case .warmStartFa: Self.shown(warmStartFa, unless: Tuning.warmStartFa, as: Self.decimal)
        case .warmStartFb: Self.shown(warmStartFb, unless: Tuning.warmStartFb, as: Self.decimal)
        case .minSegmentDuration: Self.shown(minSegmentDurationSeconds, unless: Tuning.minSegmentDurationSeconds, as: Self.seconds)
        case .excludeOverlap: excludeOverlap == Tuning.excludeOverlap ? nil : "off"
        case .openAIAuthentication: Self.shown(openAIAPIKeyPlacement, unless: .bearerToken, as: \.label)
        case .openAIHeaderName: openAIAPIKeyPlacement == .customHeader ? openAIAPIKeyHeaderName : nil
        case .openAITemperature: openAITemperature.map(Self.plain)
        case .openAITopP: openAITopP.map(Self.plain)
        default: nil
        }
    }

    private static func shown<Value: Equatable>(
        _ value: Value, unless standard: Value, as text: (Value) -> String,
    ) -> String? {
        value == standard ? nil : text(value)
    }

    private static func shown<Value: BinaryFloatingPoint>(
        _ value: Value, unless standard: Value, as text: (Value) -> String,
    ) -> String? {
        value.isSameSetting(as: standard) ? nil : text(value)
    }

    private var terminologyRulesSummary: String? {
        if usesTerminologyRulesFile { return "From a file" }
        guard case let .rules(diagnostics) = terminologyRulesValidation, diagnostics.activeRuleCount > 0 else { return nil }
        return diagnostics.activeRuleCount == 1 ? "1 rule" : "\(diagnostics.activeRuleCount) rules"
    }

    private static func seconds(_ value: Double) -> String {
        "\(plain(value)) s"
    }

    private static func percent(_ share: Double) -> String {
        "\(Int((share * 100).rounded())) %"
    }

    /// As the sliders' rows show it.
    private static func decimal(_ value: Double) -> String {
        String(format: "%.2f", value)
    }

    private static func plain(_ value: Double) -> String {
        String(format: "%g", value)
    }
}

extension BinaryFloatingPoint {
    /// Whether two values of a setting are the same one. A slider moved back to
    /// its default ends a rounding error beside it, far below any step.
    func isSameSetting(as other: Self) -> Bool {
        abs(self - other) < 1 / 100_000
    }
}
