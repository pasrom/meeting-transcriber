/// What the menu shows for live captions, standalone or a recording's, from plain
/// values so the wording is testable without the controller.
struct StandaloneCaptionsMenuItem: Equatable {
    var isOn = false
    var isWaitingForRecording = false
    var isPaused = false
    /// Whether that recording is captioned.
    var recordingIsCaptioned = true
    /// `LiveTranscriptionCoordinator.recordingCaptionsRunning`.
    var recordingCaptionsRunning = false
    /// `LiveTranscriptionCoordinator.recordingCaptionsStopped`.
    var recordingCaptionsStopped = false
    /// Whether live captions can run at all (`AppSettings.liveCaptionsRoutable`).
    var available = false
    /// Whether a source app is chosen (`AppSettings.standaloneCaptionsAppBundleIDOrNil != nil`).
    var hasSourceApp = true
    var failure: String?
    var silenceHint: String?

    @MainActor
    init(
        _ controller: StandaloneCaptionsController,
        available: Bool,
        hasSourceApp: Bool,
        recordingCaptionsRunning: Bool = false,
        recordingCaptionsStopped: Bool = false,
    ) {
        isOn = controller.isEnabled
        isWaitingForRecording = controller.isWaitingForRecording
        isPaused = controller.isPaused
        recordingIsCaptioned = controller.recordingIsCaptioned
        self.recordingCaptionsRunning = recordingCaptionsRunning
        self.recordingCaptionsStopped = recordingCaptionsStopped
        self.available = available
        self.hasSourceApp = hasSourceApp
        failure = controller.failure
        silenceHint = controller.silenceHint
    }

    init(
        isOn: Bool = false, isWaitingForRecording: Bool = false, isPaused: Bool = false, recordingIsCaptioned: Bool = true,
        recordingCaptionsRunning: Bool = false, recordingCaptionsStopped: Bool = false,
        available: Bool = false, hasSourceApp: Bool = true, failure: String? = nil, silenceHint: String? = nil,
    ) {
        self.isOn = isOn
        self.isWaitingForRecording = isWaitingForRecording
        self.isPaused = isPaused
        self.recordingIsCaptioned = recordingIsCaptioned
        self.recordingCaptionsRunning = recordingCaptionsRunning
        self.recordingCaptionsStopped = recordingCaptionsStopped
        self.available = available
        self.hasSourceApp = hasSourceApp
        self.failure = failure
        self.silenceHint = silenceHint
    }

    /// Whether pressing the item stops captions. After a stop it resumes the recording's,
    /// also with Always on.
    var showsStop: Bool {
        recordingCaptionsRunning || isOn && !recordingCaptionsStopped
    }

    var title: String {
        showsStop ? "Stop Live Captions" : "Start Live Captions"
    }

    /// The item's hover text.
    var help: String {
        if recordingCaptionsRunning { return "Stop captions for this recording" }
        if recordingCaptionsStopped { return "Resume captions for this recording" }
        return disabledReason ?? "Show live captions of the chosen app without recording"
    }

    /// The line under the status header, nil when there is nothing to say.
    var statusLine: String? {
        if let failure { return failure }
        if let silenceHint { return silenceHint }
        if isWaitingForRecording {
            return recordingIsCaptioned
                ? "Live captions continue after this recording" : "Live captions start after this recording"
        }
        if isPaused { return Self.pausedLine }
        if isOn { return "Live captions on, not recording" }
        return nil
    }

    /// Also what the menu shows for a recording paused the same way.
    static let pausedLine = "Live captions paused (overlay hidden)"

    /// What the menu shows while a recording's captions wait (`LiveTranscriptionCoordinator.captionsWaiting`).
    static let waitingLine = "Live captions start once the previous ones are done"

    /// Why the item is disabled, nil when it is enabled. Running captions can always
    /// stop, and a recording's stopped ones resume without a source app.
    var disabledReason: String? {
        if showsStop || recordingCaptionsStopped { return nil }
        if !available { return StandaloneCaptionsController.unavailableMessage }
        if !hasSourceApp { return StandaloneCaptionsController.noAppChosenMessage }
        return nil
    }
}
