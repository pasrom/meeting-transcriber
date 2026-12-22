#if !APPSTORE
    /// `GET /v1/mic-mute` reads the current state. POST sets an explicit
    /// state so that retrying a request cannot toggle the microphone.
    package enum MicMuteAction {
        case read
        case set(Bool)
    }

    /// The current recording's microphone mute state. When `canMute` is
    /// false there is no microphone track to control, and `muted` is a
    /// placeholder. This can be temporary between recordings.
    package struct MicMuteStatusDTO: Encodable {
        package let canMute: Bool
        package let muted: Bool

        package init(canMute: Bool, muted: Bool) {
            self.canMute = canMute
            self.muted = muted
        }

        package static let unavailable = Self(canMute: false, muted: false)
    }
#endif
