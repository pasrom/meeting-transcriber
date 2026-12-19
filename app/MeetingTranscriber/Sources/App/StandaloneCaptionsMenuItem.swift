/// What the menu shows for standalone live captions, from plain
/// values so the wording is testable without the controller.
struct StandaloneCaptionsMenuItem: Equatable {
    var isOn = false
    var isWaitingForRecording = false
    var isPaused = false
    /// Whether that recording is captioned.
    var recordingIsCaptioned = true
    /// Whether live captions can run at all (`AppSettings.liveCaptionsRoutable`).
    var available = false
    /// Whether a source app is chosen (`AppSettings.standaloneCaptionsAppBundleIDOrNil != nil`).
    var hasSourceApp = true
    var failure: String?
    var silenceHint: String?

    @MainActor
    init(_ controller: StandaloneCaptionsController, available: Bool, hasSourceApp: Bool) {
        isOn = controller.isEnabled
        isWaitingForRecording = controller.isWaitingForRecording
        isPaused = controller.isPaused
        recordingIsCaptioned = controller.recordingIsCaptioned
        self.available = available
        self.hasSourceApp = hasSourceApp
        failure = controller.failure
        silenceHint = controller.silenceHint
    }

    init(
        isOn: Bool = false, isWaitingForRecording: Bool = false, isPaused: Bool = false, recordingIsCaptioned: Bool = true,
        available: Bool = false, hasSourceApp: Bool = true, failure: String? = nil, silenceHint: String? = nil,
    ) {
        self.isOn = isOn
        self.isWaitingForRecording = isWaitingForRecording
        self.isPaused = isPaused
        self.recordingIsCaptioned = recordingIsCaptioned
        self.available = available
        self.hasSourceApp = hasSourceApp
        self.failure = failure
        self.silenceHint = silenceHint
    }

    var title: String {
        isOn ? "Stop Live Captions" : "Start Live Captions"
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

    /// Why the item is disabled, nil when it is enabled. A running toggle can always stop.
    var disabledReason: String? {
        if isOn { return nil }
        if !available { return StandaloneCaptionsController.unavailableMessage }
        if !hasSourceApp { return StandaloneCaptionsController.noAppChosenMessage }
        return nil
    }
}
