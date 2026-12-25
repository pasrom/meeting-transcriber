/// What a connection test in Settings reported (the OpenAI-compatible endpoint
/// in `MeetingNotesSettingsView`, Notion in `NotionExportSettingsModel`): a line of
/// text to show next to the button, as success or failure.
enum ConnectionTestResult {
    case success(String)
    case failure(String)
}
