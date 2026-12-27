import Audio
import AudioTapLib
import Core

/// What one track of the test recording carried, gathered while it ran.
struct TrackEvidence: Equatable {
    private(set) var gotBuffers = false
    /// A sample that was not zero.
    private(set) var gotSignal = false
    private(set) var peakDBFS = -120.0

    mutating func note(levelDBFS: Double, ages: ChannelSignalAges) {
        if ages.secondsSinceLastBuffer != nil { gotBuffers = true }
        if ages.secondsSinceLastEnergy != nil { gotSignal = true }
        peakDBFS = max(peakDBFS, levelDBFS)
    }

    /// `threshold` is the level a usable track reaches at its loudest.
    func verdict(threshold: Double) -> TrackVerdict {
        if gotSignal { return peakDBFS >= threshold ? .recorded : .tooQuiet }
        return gotBuffers ? .onlyZeros : .nothingArrived
    }
}

/// How one track of the test recording did.
enum TrackVerdict: Equatable {
    case recorded
    /// Sound arrived, but below the level of speech.
    case tooQuiet
    /// Buffers arrived and every sample was zero.
    case onlyZeros
    case nothingArrived
    /// The microphone was refused.
    case notAllowed
    /// "No microphone" is on in Settings.
    case turnedOff
    /// The test sound could not be played, so nothing can be said about the app side.
    case soundNotPlayed
    /// The capture could not be started. The reason is in the log: it is worded
    /// by the system, not for the user.
    case notStarted

    enum Tone { case good, bad, neutral }

    var tone: Tone {
        switch self {
        case .recorded: .good
        case .tooQuiet, .onlyZeros, .nothingArrived, .notAllowed, .notStarted: .bad
        case .turnedOff, .soundNotPlayed: .neutral
        }
    }

    /// The verdict in a few words.
    var title: String {
        switch self {
        case .recorded: "Works"
        case .tooQuiet: "Too quiet"
        case .onlyZeros, .nothingArrived: "Silent"
        case .notAllowed: "Not allowed"
        case .turnedOff: "Off"
        case .soundNotPlayed: "Not tested"
        case .notStarted: "Could not start"
        }
    }

    /// What to do next, and the panes of System Settings to do it in.
    struct NextStep: Equatable {
        let text: String
        var panes: [SystemSettingsPane] = []
    }

    /// Nil when there is nothing to do.
    ///
    /// For app audio the permission comes first: macOS does not say that it is
    /// missing, the track is just zeros, and it is the one cause a new install
    /// is likely to have. The output device is named only when a second test in a
    /// row brought nothing either (`isRepeated`).
    func nextStep(for track: RecordingTest.Track, isRepeated: Bool = false) -> NextStep? {
        switch (self, track) {
        case (.recorded, _):
            nil

        case (.tooQuiet, .microphone):
            NextStep(
                text: "Say a few words while the test runs. If it stays this quiet, choose another microphone or raise its "
                    + "input volume.",
                panes: [.sound],
            )

        case (.onlyZeros, .microphone):
            NextStep(
                text: "The microphone sends only silence. Check for a mute switch, or choose another microphone.",
                panes: [.sound],
            )

        case (.nothingArrived, .microphone):
            NextStep(text: "The microphone did not respond. Reconnect it or choose another one.", panes: [.sound])

        case (.notAllowed, _):
            NextStep(text: "This app may not use the microphone. Allow it, then test again.", panes: [.microphone])

        case (.turnedOff, _):
            NextStep(text: "\(SettingID.noMicrophone.tab.location) is set to record without a microphone.")

        case (.nothingArrived, .app), (.onlyZeros, .app), (.tooQuiet, .app):
            if isRepeated {
                NextStep(
                    text: "Still no sound. If the permission is on, choose another output device.",
                    panes: [.screenCapture, .sound],
                )
            } else {
                NextStep(
                    text: "No sound arrived. If you just gave permission, test again. Otherwise check the permission.",
                    panes: [.screenCapture],
                )
            }

        case (.soundNotPlayed, _):
            NextStep(
                text: "The test sound could not be played, so this side was not tested. Your next call will show whether "
                    + "it works.",
            )

        case (.notStarted, .microphone):
            NextStep(
                text: "The microphone could not be opened. Reconnect it or choose another one, then test again.",
                panes: [.sound],
            )

        case (.notStarted, .app):
            NextStep(
                text: "The audio of other apps could not be recorded. Choose another output device, then test again.",
                panes: [.sound],
            )
        }
    }

    /// The sound was played and did not arrive, whatever the cause.
    var isSilentApp: Bool {
        switch self {
        case .tooQuiet, .onlyZeros, .nothingArrived: true
        case .recorded, .notAllowed, .turnedOff, .soundNotPlayed, .notStarted: false
        }
    }
}
