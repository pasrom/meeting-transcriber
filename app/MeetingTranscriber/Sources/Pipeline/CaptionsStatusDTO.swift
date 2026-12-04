import Foundation

/// Wire shape for `GET`/`POST /v1/captions`: live captions without a recording
/// (the "Always" choice), as a small projection a remote key can poll.
/// Also the `standalone` part of `/state.liveCaptions`.
package struct CaptionsStatusDTO: Codable, Equatable {
    /// Whether they are on ("Always"), also while a recording holds the audio.
    let on: Bool
    /// Whether their own capture runs now.
    let capturing: Bool
    /// On, while a recording supplies the audio; they resume when it ends.
    let waitingForRecording: Bool
    /// On, with no caption bar and no caption file to show or save them, so nothing
    /// is captured until either comes back.
    let paused: Bool
    /// Bundle ID of the app they hear, nil when no app is chosen.
    let source: String?
    let includeMic: Bool
    /// Why they turned off or were refused, if they did.
    let failure: String?
    /// Set when the capture has heard only digital silence, which a missing
    /// audio-capture permission also produces.
    let silenceHint: String?

    package init(
        on: Bool,
        capturing: Bool,
        waitingForRecording: Bool,
        paused: Bool,
        source: String?,
        includeMic: Bool,
        failure: String?,
        silenceHint: String?,
    ) {
        self.on = on
        self.capturing = capturing
        self.waitingForRecording = waitingForRecording
        self.paused = paused
        self.source = source
        self.includeMic = includeMic
        self.failure = failure
        self.silenceHint = silenceHint
    }

    package static let off = Self(
        on: false, capturing: false, waitingForRecording: false, paused: false, source: nil, includeMic: false,
        failure: nil, silenceHint: nil,
    )
}

/// What a `POST /v1/captions` asks for: idempotent verbs plus `toggle`, as `/v1/watch`.
package enum CaptionsAction: String, Codable {
    case start
    case stop
    case toggle
}

/// What a captions request achieved, one case per status code. Not `Codable`,
/// for the reason `WatchControlOutcome` gives.
package enum CaptionsControlOutcome: Equatable {
    /// → 200
    case changed
    /// Already as asked. → 200
    case unchanged
    /// Refused until something changes: no captions for this engine and language,
    /// no app chosen, the first-use model download not agreed to in Settings, the
    /// chosen app not running, or the app quitting. The body's `failure` says which. → 412
    case refused
    /// Accepted but the capture did not start. → 503
    case failed
    /// A later action reversed it before it applied. → 409
    case superseded
}

/// Request body for `POST /v1/captions`; an unknown action is a 400.
package struct CaptionsActionPayload: Codable, Equatable {
    package let action: CaptionsAction
}
