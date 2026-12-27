#if !APPSTORE
    import Automation
#endif
import Core
import Detection
import Foundation

/// Which detection strategies auto-watch runs, and how the "Apps to Watch"
/// toggles filter them. Line-cap split out of `WatchingController`; both are
/// static and take their settings as a parameter, so nothing here touches the
/// controller's own state.
@MainActor
extension WatchingController {
    /// The auto-detect detector, filtered by the user's "Apps to Watch" toggles
    /// (`settings.watchApps`). Extracted so the toggle → detection wiring is
    /// unit-testable without spinning up a watch loop.
    static func defaultDetector(settings: AppSettings) -> any MeetingDetecting {
        CompositeMeetingDetector(defaultDetectors(settings: settings))
    }

    /// The strategies `defaultDetector` composes, in priority order. Split out
    /// so the toggle wiring stays assertable: a test can configure one
    /// strategy's injectable providers without reaching into the composite.
    static func defaultDetectors(settings: AppSettings) -> [any MeetingDetecting] {
        // All of these read the settings on each poll rather than once here, so
        // a change in Settings takes effect without restarting the watch loop.
        let includesSimulator = detectsSimulator()
        let assertions = PowerAssertionDetector { [settings] in
            PowerAssertionDetector.patterns(watching: settings.watchApps, includingSimulator: includesSimulator)
        }
        let mic = MicInputDetector(patterns: micPatterns(settings: settings))
        let isDenied: (String) -> Bool = { [settings] app in
            settings.consentDeniedApps.contains(app)
        }
        assertions.isIdentityDenied = isDenied
        mic.isIdentityDenied = isDenied
        return [assertions, mic]
    }

    /// Whether a meeting of `tools/meeting-simulator` counts. The scripts that
    /// use it start the app with the debug server's environment variable; the
    /// switch in Settings, which users leave on, does not count.
    static func detectsSimulator(
        inDebugBuild: Bool = isDebugBuild, withServerVariable: Bool = hasServerVariable,
    ) -> Bool {
        inDebugBuild || withServerVariable
    }

    static var isDebugBuild: Bool {
        #if DEBUG
            true
        #else
            false
        #endif
    }

    static var hasServerVariable: Bool {
        #if APPSTORE
            false
        #else
            DebugRPCServer.enabled
        #endif
    }

    /// The microphone patterns for the current choice, built again only when
    /// the choice changes: an added app is filed under the display name macOS
    /// gives for it, and that name must not change between two polls because
    /// the app is being updated just then.
    static func micPatterns(
        settings: AppSettings,
        build: @escaping ([String], [String]) -> [MicInputDetector.MicPattern] = { apps, added in
            MicInputDetector.patterns(watching: apps, customBundleIDs: added)
        },
    ) -> () -> [MicInputDetector.MicPattern] {
        var last: (apps: [String], added: [String], patterns: [MicInputDetector.MicPattern])?
        return { [settings] in
            let apps = settings.watchApps
            let added = settings.watchCustomApps
            if let last, last.apps == apps, last.added == added { return last.patterns }
            let patterns = build(apps, added)
            last = (apps, added, patterns)
            return patterns
        }
    }
}
