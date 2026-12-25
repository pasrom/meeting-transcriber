import Foundation

/// From where echoed remote speech is removed: the one choice Settings offers
/// over the two stored switches.
package enum EchoRemoval: CaseIterable, Identifiable {
    case off, transcript, microphoneAudio

    package var id: Self {
        self
    }

    package var label: String {
        switch self {
        case .off: "Off"
        case .transcript: "Transcript"
        case .microphoneAudio: "Microphone Audio"
        }
    }
}

package extension AppSettings {
    /// Reads and writes `echoCancellationEnabled` and `echoDedupEnabled`, which
    /// stay what is stored. Cancellation wins where both are on, as it does for
    /// a recording (`EchoRemedy`). Earlier versions could store that; it keeps
    /// its fallback on the transcript until a choice is made here.
    var echoRemoval: EchoRemoval {
        get {
            if echoCancellationEnabled { return .microphoneAudio }
            return echoDedupEnabled ? .transcript : .off
        }
        set {
            echoCancellationEnabled = newValue == .microphoneAudio
            // Off for the audio too: the transcript repair can take the user's
            // own words for echo, so it must not stand in without being chosen.
            echoDedupEnabled = newValue == .transcript
        }
    }
}
