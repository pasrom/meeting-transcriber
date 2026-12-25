import Foundation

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
