#if !APPSTORE
    import Pipeline

    /// What the `/v1/captions` routes do, wired to `StandaloneCaptionsController`
    /// in `AppState.buildDebugRPCServer`. The defaults report captions off and
    /// fail every action.
    package struct CaptionsRPCActions {
        /// `GET /v1/captions`, and the body of every `POST` answer but a 400.
        var status: () -> CaptionsStatusDTO
        /// `POST /v1/captions`: what the action achieved.
        var control: (CaptionsAction) async -> CaptionsControlOutcome

        package init(
            status: @escaping () -> CaptionsStatusDTO = { .off },
            control: @escaping (CaptionsAction) async -> CaptionsControlOutcome = { _ in .failed },
        ) {
            self.status = status
            self.control = control
        }
    }
#endif
