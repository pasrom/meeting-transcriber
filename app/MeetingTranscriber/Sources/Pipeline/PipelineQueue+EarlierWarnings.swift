import Core

extension PipelineQueue {
    // swiftlint:disable settings_location - the places as those versions named them
    /// Warnings as earlier versions saved them with a job, by what they say
    /// today. A warning is matched by its text when its cause is gone, so one
    /// that names a place in Settings would stay with a restored job for good
    /// once that place has moved.
    private static let earlierWarningTexts = [
        "Choose a meeting notes provider in Settings → Output to make the meeting notes": notesRetryNoProviderWarning,
        "Notion export skipped: add an API token and choose a database in Settings → Output": notionExportUnconfiguredWarning,
    ]
    // swiftlint:enable settings_location

    /// Brings the warnings of jobs an earlier version saved to today's texts.
    static func updateEarlierWarnings(in loaded: inout [PipelineJob]) {
        for index in loaded.indices {
            loaded[index].warnings = loaded[index].warnings.map { earlierWarningTexts[$0] ?? $0 }
        }
    }
}
