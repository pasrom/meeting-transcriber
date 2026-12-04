#if !APPSTORE
    /// `/state.liveCaptions`, split from `RPCStateSnapshot.swift` (line cap).
    extension RPCStateSnapshot {
        struct LiveCaptions: Codable {
            let hypothesisMic: String
            let hypothesisApp: String
            let recentFinals: [LiveCaptionLine]
            /// The caption model warm-up: "none", "preparing", "ready" or "failed".
            let warmup: String
            /// The load error when `warmup` is "failed".
            let warmupFailure: String?
            /// True while auto-detect holds captions to detect the recording's language.
            let detectingLanguage: Bool
            /// True while a recording's captions are paused: the bar is hidden and no live transcript file is open.
            let paused: Bool
            /// Live captions without a recording, as `/v1/captions` reports them.
            let standalone: CaptionsStatusDTO

            static let empty = Self(
                hypothesisMic: "", hypothesisApp: "", recentFinals: [], warmup: "none", warmupFailure: nil,
                detectingLanguage: false, paused: false, standalone: .off,
            )
        }
    }
#endif
