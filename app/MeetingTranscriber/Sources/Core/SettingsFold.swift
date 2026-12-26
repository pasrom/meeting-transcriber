/// A group of rows shown closed until it is opened: what few people change, or
/// only read. Its name says what is inside, never just "Advanced".
package enum SettingsFold: String, CaseIterable {
    case meetingTiming, captureRepair, speechThreshold, preferredSpellings, captionStyle
    case speakerCount, diarizationTuning, olderRecordings, connectionOptions
    case recognitionStats, processingStats, buildDetails

    package var title: String {
        switch self {
        case .meetingTiming: "Timing"
        case .captureRepair: "Automatic Repair"
        case .speechThreshold: "Sensitivity"
        case .preferredSpellings: "Spelling Corrections"
        case .captionStyle: "Appearance"
        case .speakerCount: "Number of Speakers"
        case .diarizationTuning: "Diarization Tuning (Experimental)"
        case .olderRecordings: "Convert to FLAC"
        case .connectionOptions: "Authentication and Sampling"
        case .recognitionStats: "Speaker Confirmations"
        case .processingStats: "Average Durations"
        case .buildDetails: "Build Details"
        }
    }

    /// In catalog order. Empty for a group that only shows something.
    package var settings: [SettingID] {
        SettingID.allCases.filter { $0.entry.fold == self }
    }
}
