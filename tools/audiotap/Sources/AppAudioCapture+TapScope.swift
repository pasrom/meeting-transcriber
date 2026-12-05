import CoreAudio
import Foundation
import os

private let logger = Logger(subsystem: "com.meetingtranscriber.audiotap", category: "AppAudioCapture")

/// What the tap hears under each `AppTapScope`, and its description.
@available(macOS 14.2, *)
extension AppAudioCapture {
    /// The processes a `.processes` tap hears, empty for a system-wide one.
    func tapTargets() throws -> [TappedProcess] {
        guard tapScope == .processes else {
            logger.info("App audio tap: all processes except this one")
            return []
        }
        let translated = try translatePIDs()
        // Always logged with exe names so a "silent _app.wav" report can be
        // triaged without Verbose Audio Logging: process names like
        // "MSTeams Helper (Renderer)" make issue-#84-style failures actionable.
        logger.info(
            "App audio tap: \(translated.count) PID(s) [\(pidSummary(translated.map(\.pid)), privacy: .public)]",
        )
        return translated
    }

    /// `ownProcess` is this process's audio object, which a test supplies: not every host registers one.
    func makeTapDescription(
        for translated: [TappedProcess], ownProcess: AudioObjectID? = AppAudioCapture.translatePID(getpid()),
    ) throws -> CATapDescription {
        switch tapScope {
        case .processes:
            CATapDescription(stereoMixdownOfProcesses: translated.map(\.audioObjectID))

        case .systemWide:
            try CATapDescription(stereoGlobalTapButExcludeProcesses: [Self.selfExclusion(ownProcess)])
        }
    }

    /// A system-wide tap without this process excluded would hear the app's own
    /// playback (a speaker-naming snippet), so a failed lookup refuses the tap.
    static func selfExclusion(_ own: AudioObjectID?) throws -> AudioObjectID {
        guard let own else {
            throw NSError(
                domain: "audiotap", code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Failed to translate this process to an audio object"],
            )
        }
        return own
    }
}
