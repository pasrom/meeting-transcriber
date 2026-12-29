import AppKit
import Core
import Detection
import Pipeline
import SwiftUI
import UniformTypeIdentifiers
import UserNotifications

/// Settings → Meetings: which apps start a recording and when one ends.
struct MeetingsSettingsView: View {
    @Bindable var settings: AppSettings

    /// Latest notification visibility from `PermissionsController`, or nil
    /// before the first check. Browser-meeting recording depends on it (the
    /// consent prompt is a notification), and nothing else in the app can say so
    /// without using the channel that is broken.
    var notificationVisibility: NotificationVisibility?

    @State private var addAppRefusals: [String] = []

    /// Nil until the first permission check. The case, not just the message:
    /// how total the failure is decides the headline.
    private var browserConsentReadiness: BrowserConsentReadiness? {
        guard let notificationVisibility else { return nil }
        return BrowserConsentReadiness.evaluate(
            browserMeetingsEnabled: settings.watchBrowserMeetings,
            visibility: notificationVisibility,
        )
    }

    var body: some View {
        // Once per drawing: each look at the rows asks macOS for the added apps' names.
        let rows = settings.watchedAppRows
        let anAppAsksFirst = rows.contains { settings.watchChoice(for: $0) == .askFirst }
        let focusHint = FocusHint.place(
            anAppAsksFirst: anAppAsksFirst, browserMeetings: settings.watchBrowserMeetings, visibility: notificationVisibility,
        )
        Form {
            AppsToWatchSection(
                settings: settings, rows: rows, anAppAsksFirst: anAppAsksFirst, showsFocusHint: focusHint == .appsToWatch,
                notificationVisibility: notificationVisibility,
            ) { addAppRow }

            Section(.browserMeetings) {
                SettingToggle(.watchBrowserMeetings, isOn: $settings.watchBrowserMeetings)
                Text(Self.browserMeetingsCaption)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                browserConsentWarning
                if focusHint == .browserMeetings { FocusHint() }
            }

            NeverRecordedAppsSection(settings: settings)

            Section(.detection) {
                SettingsFoldRows(fold: .meetingTiming, settings: settings) {
                    secondsRow(.pollInterval, $settings.pollInterval, in: 1 ... 30, step: 0.5, stepperID: A11yID.pollIntervalStepper)
                    secondsRow(.gracePeriod, $settings.endGrace, in: 1 ... 120, step: 1, stepperID: A11yID.gracePeriodStepper)
                    Text(Self.gracePeriodCaption)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
    }

    private func secondsRow(
        _ setting: SettingID, _ seconds: Binding<Double>, in range: ClosedRange<Double>, step: Double, stepperID: String,
    ) -> some View {
        HStack {
            Text(setting)
            Spacer()
            TextField("", value: seconds, format: .number)
                .frame(width: 60)
                .multilineTextAlignment(.trailing)
                .accessibilityLabel(setting)
                .accessibilityIdentifier(setting.id)
            Stepper("", value: seconds, in: range, step: step)
                .labelsHidden()
                .accessibilityLabel(setting)
                .accessibilityIdentifier(stepperID)
            Text("seconds").foregroundStyle(.secondary)
        }
        .settingRow(setting)
    }

    private var addAppRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            SettingButton(.watchCustomApps, action: addCustomApps)
            Text("A call in an added app is noticed when the app keeps the microphone busy for a few seconds.")
                .font(.caption)
                .foregroundStyle(.secondary)
            ForEach(addAppRefusals, id: \.self) { refusal in
                Text(refusal)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
    }

    private func addCustomApps() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = true
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        guard panel.runModal() == .OK else { return }
        addAppRefusals = addWatchedApps(at: panel.urls)
    }

    @discardableResult
    func addWatchedApps(at urls: [URL]) -> [String] {
        var refusals: [String] = []
        for url in urls {
            guard let bundle = Bundle(url: url), let bundleID = bundle.bundleIdentifier else { continue }
            let name = url.deletingPathExtension().lastPathComponent
            if let refusal = Self.watchRefusal(name: name, bundleID: bundleID, info: bundle.infoDictionary ?? [:]) {
                if !refusals.contains(refusal) {
                    refusals.append(refusal)
                }
            } else if !settings.watchCustomApps.contains(bundleID) {
                settings.watchAddedApp(bundleID)
            }
        }
        return refusals
    }

    static let gracePeriodCaption = """
    How long after a meeting disappears its recording goes on. For a meeting in a browser that is at least a minute, \
    so that a short network failure does not end the recording.
    """

    /// Safari is named only where it is detected: the App Store build cannot
    /// attribute WebKit's GPU process to Safari (`MicInputDetector.patterns(watching:)`).
    #if APPSTORE
        static let browserMeetingsCaption = """
        Google Meet, Whereby, and Zoom or Teams on the web, in Firefox and Chromium browsers such as Chrome. \
        The app asks first and records only if you agree. Other apps that place calls, or a page in Firefox \
        that only uses the microphone, can lead to the question too; "Never for this app" ends it for that app.
        """
    #else
        static let browserMeetingsCaption = """
        Google Meet, Whereby, and Zoom or Teams on the web, in Safari, Firefox and Chromium browsers such as Chrome. \
        The app asks first and records only if you agree. Other apps that place calls, or a page in Safari or Firefox \
        that only uses the microphone, can lead to the question too; "Never for this app" ends it for that app.
        """
    #endif

    static func watchRefusal(
        name: String,
        bundleID: String,
        info: [String: Any],
        ownBundleID: String? = Bundle.main.bundleIdentifier,
    ) -> String? {
        if bundleID == ownBundleID {
            return "\(name) can't watch itself."
        }
        let executable = info["CFBundleExecutable"] as? String
        let builtInName = MicInputDetector.defaultPatterns.first { $0.matches(bundleID: bundleID) }?.appName
            ?? PowerAssertionDetector.defaultPatterns.first { executable.map($0.processNames.contains) ?? false }?.appName
        if let builtInName {
            return "\(builtInName) has its own row above."
        }
        guard isBrowser(info: info) else { return nil }
        return "\(name) is a browser and can't be watched as an app. Turn on \"\(SettingID.watchBrowserMeetings.name)\" below instead."
    }

    private static func isBrowser(info: [String: Any]) -> Bool {
        let urlTypes = info["CFBundleURLTypes"] as? [[String: Any]] ?? []
        let schemes = urlTypes.flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] }
        let documentTypes = info["CFBundleDocumentTypes"] as? [[String: Any]] ?? []
        let contentTypes = documentTypes.flatMap { $0["LSItemContentTypes"] as? [String] ?? [] }
        let extensions = documentTypes.flatMap { $0["CFBundleTypeExtensions"] as? [String] ?? [] }
        let opensWeb = schemes.contains { ["http", "https"].contains($0.lowercased()) }
        let opensHTML = contentTypes.contains { ["public.html", "public.xhtml"].contains($0) }
            || extensions.contains { ["html", "htm", "xhtml", "shtml"].contains($0.lowercased()) }
        return opensWeb && opensHTML
    }

    /// Warns when browser watching is on but the consent prompt cannot reach the
    /// user. Rendered here rather than as a notification for the obvious reason,
    /// and kept out of the menu-bar permission badge because this permission only
    /// matters for this one opt-in feature.
    @ViewBuilder private var browserConsentWarning: some View {
        if let readiness = browserConsentReadiness,
           let headline = readiness.headline,
           let warning = readiness.warning {
            ConsentWarningBox(
                headline: headline,
                message: warning,
                messageID: A11yID.browserConsentWarning,
                buttonID: A11yID.browserNotificationSettingsButton,
            )
        }
    }
}
