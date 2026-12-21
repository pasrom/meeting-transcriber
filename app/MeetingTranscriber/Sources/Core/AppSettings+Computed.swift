import Foundation

/// Values derived from the stored `AppSettings` toggles. Split out of
/// `AppSettings.swift` purely to keep that file under the `file_length` limit;
/// there is no behavioural difference from declaring these inline.
package extension AppSettings {
    /// WhisperKit language as an optional value. Empty string means the engine
    /// should auto-detect the language.
    var whisperLanguageOrNil: String? {
        whisperLanguage.isEmpty ? nil : whisperLanguage
    }

    /// Whether the engine and language have a caption backend, with
    /// `liveTranscriptionEnabled` on or off: what live captions without a recording need.
    var liveCaptionsRoutable: Bool {
        LiveCaptionsGate.captionsAvailable(
            liveEnabled: true,
            engineLanguage: activeEngineLanguageOrNil,
            engineSupportsLive: transcriptionEngine.supportsLiveTranscription,
        )
    }

    /// The chosen app for standalone live captions, nil when unset or blank.
    var standaloneCaptionsAppBundleIDOrNil: String? {
        guard let id = standaloneCaptionsAppBundleID, !id.isEmpty else { return nil }
        return id
    }

    /// Pinned microphone as an optional value. Empty string means the system
    /// default input device.
    var micDeviceUIDOrNil: String? {
        micDeviceUID.isEmpty ? nil : micDeviceUID
    }

    /// Parakeet language hint as an optional value. Empty string means the
    /// engine should auto-detect the language.
    var parakeetLanguageOrNil: String? {
        parakeetLanguage.isEmpty ? nil : parakeetLanguage
    }

    /// The active transcription engine's EXPLICITLY configured language
    /// (ISO 639-1), or nil for auto-detect. Drives the live-caption streaming
    /// backend (`LiveCaptionsGate`): `en` → Parakeet EOU streaming, a language
    /// Nemotron was trained on → Nemotron multilingual streaming, nil (auto-detect)
    /// or any other language → engine-driven re-transcribe.
    var activeEngineLanguageOrNil: String? {
        switch transcriptionEngine {
        case .whisperKit: whisperLanguageOrNil
        case .parakeet: parakeetLanguageOrNil
        case .cohere: cohereLanguageOrNil
        }
    }

    /// The meeting apps the user opted to watch. Drives auto-detection: the
    /// `WatchingController` default detector keeps only the assertion patterns
    /// whose app is listed here (`PowerAssertionDetector.patterns(watching:)`),
    /// read on every poll, so a change applies while watching runs.
    var watchApps: [String] {
        var apps: [String] = []
        if watchTeams { apps.append("Microsoft Teams") }
        if watchZoom { apps.append("Zoom") }
        if watchWebex { apps.append("Webex") }
        if watchBrowserMeetings { apps.append(AppMeetingPattern.browserMeetings.appName) }
        if watchWeChat { apps.append(AppMeetingPattern.wechat.appName) }
        if watchTencentMeeting { apps.append(AppMeetingPattern.tencentMeeting.appName) }
        if watchFaceTime { apps.append(AppMeetingPattern.faceTime.appName) }
        if watchWhatsApp { apps.append(AppMeetingPattern.whatsApp.appName) }
        if watchSlack { apps.append(AppMeetingPattern.slack.appName) }
        if watchDiscord { apps.append(AppMeetingPattern.discord.appName) }
        return apps
    }

    /// Whether any app under Apps to Watch is on, built in or added.
    var watchesNativeApps: Bool {
        !watchCustomApps.isEmpty || watchApps.contains { $0 != AppMeetingPattern.browserMeetings.appName }
    }
}
