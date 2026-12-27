/// What a connection test in Settings reported (the OpenAI-compatible endpoint
/// in `MeetingNotesSettingsView`, Notion in `NotionExportSettingsModel`): a line of
/// text to show next to the button, as success or failure.
enum ConnectionTestResult {
    case success(String)
    case failure(String)

    /// A server may answer without listing any model.
    static func connected(modelCount: Int) -> Self {
        switch modelCount {
        case 0: .success("Connected")
        case 1: .success("Connected (1 model)")
        default: .success("Connected (\(modelCount) models)")
        }
    }
}
