import Core
import Foundation
import os

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "FirstLaunch")

/// The first step of a launch that goes on, once `InstanceLock` has let it.
enum FirstLaunch {
    /// Gives a new install its languages, no notes provider and the welcome window,
    /// then takes over the liveness marker.
    ///
    /// The traces are handed in and have no default: when they are read decides
    /// what they say, see `AppLauncher.main()`. New is also an install whose
    /// preferences are gone and whose data is not (`InstallTraces`): no transcript
    /// of it goes to a provider the user may never have chosen.
    ///
    /// All of it is stored and not made the defaults of `AppSettings`: those apply
    /// to everyone who never picked a value, and existing users among them would
    /// find their German setup switched, or get no more notes.
    ///
    /// No provider, because the default of `AppSettings` needs something most new
    /// Macs do not have: the Claude CLI, or in the App Store build a server on this
    /// Mac. The first meeting would end with notes that failed.
    @MainActor
    static func takeOver(
        traces: InstallTraces?,
        defaults: UserDefaults = .standard,
        preferredLanguages: [String] = Locale.preferredLanguages,
        now: Date = Date(),
        arm: () -> PreviousExit = { LivenessMarker.arm() },
    ) -> PreviousExit {
        if let traces {
            let isNew = traces.isNewInstall
            if isNew {
                // The provider first: a launch cut short after any other key would
                // leave an existing install with the default one.
                if defaults.object(forKey: "protocolProvider") == nil {
                    defaults.set(ProtocolProvider.none.rawValue, forKey: "protocolProvider")
                }
                defaults.set(now, forKey: AppSettings.newInstallSinceKey)
                defaults.set(true, forKey: FirstStartWindow.pendingKey)
                InitialLanguages(preferredLanguages: preferredLanguages).store(in: defaults)
            }
            // What is stored: "none" follows the default, an empty transcript language is detected.
            let transcript = defaults.string(forKey: "whisperLanguage") ?? "none"
            let notes = defaults.string(forKey: "protocolLanguage") ?? "none"
            // The text of a value this build does not know stays out of the public log.
            let provider = defaults.object(forKey: "protocolProvider") == nil ? "default"
                : defaults.string(forKey: "protocolProvider").flatMap(ProtocolProvider.init(rawValue:))?.rawValue ?? "unknown"
            logger.notice("""
            \(isNew ? "New" : "Existing", privacy: .public) install, stored languages: \
            transcript '\(transcript, privacy: .public)', notes '\(notes, privacy: .public)'; \
            notes provider '\(provider, privacy: .public)'
            """)
        }
        return arm()
    }
}

/// The languages a new install starts with, from the languages of the Mac.
///
/// The Mac's first language decides alone. Each setting takes it if it can: a
/// Ukrainian Mac transcribes Ukrainian although the notes list has no Ukrainian.
/// Otherwise the transcript's language is detected, since a language the engine
/// is told and nobody speaks spoils the transcript, and the notes are in
/// English, which whoever uses this app's English windows can read. The Mac's
/// second language is no better guess at what a meeting is held in.
struct InitialLanguages: Equatable {
    /// `AppSettings.whisperLanguage`; empty for detection. WhisperKit is the
    /// engine of every new install, and Cohere's language follows from it.
    let transcription: String
    /// `AppSettings.protocolLanguage`.
    let notes: String

    init(preferredLanguages: [String]) {
        let code = preferredLanguages.first.flatMap { Locale.Language(identifier: $0).languageCode?.identifier } ?? ""
        // macOS says "fil" where Whisper, and so the picker, says "tl".
        let whisperCode = code == "fil" ? "tl" : code
        transcription = Self.transcribed.contains(whisperCode) ? whisperCode : ""
        let name = Locale(identifier: "en").localizedString(forLanguageCode: code) ?? ""
        notes = AppSettings.protocolLanguages.contains(name) ? name : "English"
    }

    /// What Settings offers, so that the picker shows the choice.
    private static let transcribed = Set(PickerLanguages.whisperKit.map(\.code))

    /// Fills in what is missing only: a language somebody stored stays, whatever
    /// the look for traces made of the install.
    func store(in defaults: UserDefaults) {
        for (key, value) in ["whisperLanguage": transcription, "protocolLanguage": notes]
            where defaults.object(forKey: key) == nil {
            defaults.set(value, forKey: key)
        }
    }
}
