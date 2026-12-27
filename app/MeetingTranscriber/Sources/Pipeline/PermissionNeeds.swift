import Core

/// Which permissions the chosen settings make use of. A missing one that
/// nothing uses is no problem to report: a red mark at every launch for the
/// names in Teams, on a Mac that does not watch Teams, only teaches the user to
/// ignore the mark. In doubt a permission counts as needed.
///
/// Screen Recording is not in here, it always counts: every app recording
/// started by hand is refused without it.
package struct PermissionNeeds: Equatable {
    /// Recordings, live captions and the microphone check.
    let microphone: Bool
    /// Only the participant names of a Teams meeting (`ParticipantReader`).
    let accessibility: Bool

    package static let all = Self(microphone: true, accessibility: true)

    package init(microphone: Bool, accessibility: Bool) {
        self.microphone = microphone
        self.accessibility = accessibility
    }

    @MainActor
    package init(_ settings: AppSettings) {
        self.init(microphone: !settings.noMic, accessibility: settings.watchTeams)
    }
}

package extension HealthCheckResult {
    /// The result with every permission nothing uses taken out, for what tells
    /// the user of a problem. Whether a recording may start is asked of the
    /// full result, and Settings shows what macOS says.
    func limited(to needs: PermissionNeeds) -> Self {
        Self(
            screenRecording: screenRecording,
            microphone: needs.microphone ? microphone : .notApplicable,
            accessibility: needs.accessibility ? accessibility : .notApplicable,
        )
    }
}
