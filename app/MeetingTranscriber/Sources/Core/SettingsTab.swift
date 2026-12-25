import Foundation

/// A group of panes in the sidebar: what happens to a meeting, in that order,
/// and the app itself.
package enum SettingsGroup: CaseIterable, Identifiable {
    case capture, transcript, results, app

    package var id: Self {
        self
    }

    package var title: String {
        switch self {
        case .capture: "Capture"
        case .transcript: "Transcript"
        case .results: "Results"
        case .app: "App"
        }
    }
}

/// A pane of the Settings window, in sidebar order. The raw value is part of
/// the row's accessibility identifier (`A11yID.settingsTab`).
package enum SettingsTab: String, CaseIterable, Identifiable {
    case general, meetings, audio, transcription, captions, speakers, recordings, meetingNotes, integrations, diagnostics, about

    package var id: String {
        rawValue
    }

    package var label: String {
        switch self {
        case .general: "General"
        case .meetings: "Meetings"
        case .audio: "Audio"
        case .transcription: "Transcription"
        case .captions: "Captions"
        case .speakers: "Speakers"
        case .recordings: "Recordings"
        case .meetingNotes: "Meeting Notes"
        case .integrations: "Integrations"
        case .diagnostics: "Diagnostics"
        case .about: "About"
        }
    }

    /// General stands above the groups and has none.
    package var group: SettingsGroup? {
        switch self {
        case .general: nil
        case .meetings, .audio: .capture
        case .transcription, .captions, .speakers: .transcript
        case .recordings, .meetingNotes, .integrations: .results
        case .diagnostics, .about: .app
        }
    }

    package var systemImage: String {
        switch self {
        case .general: "gear"
        case .meetings: "video"
        case .audio: "mic"
        case .transcription: "waveform"
        case .captions: "captions.bubble"
        case .speakers: "person.2"
        case .recordings: "recordingtape"
        case .meetingNotes: "doc.text"
        case .integrations: "puzzlepiece.extension"
        case .diagnostics: "wrench.and.screwdriver"
        case .about: "info.circle"
        }
    }

    /// How a text tells the user where to go: "Settings → Recordings".
    package var location: String {
        "Settings → \(label)"
    }
}
