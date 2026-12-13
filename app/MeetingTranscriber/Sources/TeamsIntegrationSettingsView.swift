import AppKit
import ApplicationServices
import SwiftUI

/// These keys are the existing V5/V6 preferences, not a second settings store.
/// The only new key permits recording the local microphone when Teams is unmuted.
/// Its default preserves the previous fail-closed microphone policy.
struct TeamsIntegrationSettingsView: View {
    @Bindable var settings: AppSettings
    @AppStorage("TeamsRecordUnmutedMic") private var recordUnmutedMic = true
    @AppStorage("TeamsAutoEnableCaptions") private var autoCaptions = true
    @AppStorage("teamsCaptureLiveCaptions") private var captureCaptions = true
    @AppStorage("TeamsCorrelateCaptions") private var correlateCaptions = true
    @State private var trusted = false
    @State private var stats: TeamsIntegrationStats?
    @State private var refreshID = 0

    var body: some View {
        Form {
            detectionSection
            microphoneSection
            captionsSection
            privacySection
            sessionSection
            correlationSection
        }
        .formStyle(.grouped)
        .onAppear { trusted = AXIsProcessTrusted() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refresh()
        }
        .task(id: refreshID) {
            let directory = settings.effectiveOutputDir
            let result = await Task.detached(priority: .utility) {
                TeamsIntegrationStats.load(outputDirectory: directory)
            }.value
            guard !Task.isCancelled else { return }
            stats = result
        }
    }

    private var detectionSection: some View {
        Section("Meeting detection") {
            Toggle("Watch Microsoft Teams meetings", isOn: $settings.watchTeams)
                .accessibilityIdentifier("teams.watch")
            LabeledContent("Accessibility", value: trusted ? "Granted" : "Not granted")
            if !trusted {
                Button("Open Accessibility Settings…") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                        NSWorkspace.shared.open(url)
                    }
                }
                hint("Accessibility is required to read the Teams microphone, meeting window and live captions.")
            }
            LabeledContent("Reliable meeting window identification", value: "Always on")
            hint("The active call window is used for the title. An unverified title is replaced with a neutral one. Participant suggestions come from observed caption speakers, not the complete meeting roster.")
        }
    }

    private var microphoneSection: some View {
        Section("Microphone privacy") {
            Toggle("Record my microphone while unmuted in Teams", isOn: $recordUnmutedMic)
                .accessibilityIdentifier("teams.recordUnmutedMic")
            LabeledContent("Unknown Teams microphone state", value: "Muted")
            hint("When off, the synchronization loop keeps the microphone track muted during automatically detected Teams meetings. When on, the recorder follows Teams Mute using periodic accessibility checks. This is not instantaneous or a substitute for recording consent. Changes to this option take effect at the next recording.")
        }
    }

    private var captionsSection: some View {
        Section("Live captions and speaker names") {
            Toggle("Automatically enable Teams live captions", isOn: $autoCaptions)
                .accessibilityIdentifier("teams.autoCaptions")
            hint("Opens the supported Teams caption controls when a call is detected. You can also enable captions manually if Teams does not expose the controls.")
            Toggle("Capture Teams captions locally", isOn: $captureCaptions)
                .accessibilityIdentifier("teams.captureCaptions")
            hint("Stores caption text and speaker names with the recording. Capture changes take effect at the next recording.")
            Toggle("Use captions to identify speakers", isOn: $correlateCaptions)
                .accessibilityIdentifier("teams.correlateCaptions")
            hint("Uses saved caption data when generating AI notes. Requires captured captions; the original transcript is preserved. Matches are probabilistic, not verified identities.")
            if correlateCaptions && !captureCaptions {
                hint("New recordings will not have caption data unless capture is enabled. Previously saved captions can still be used.")
            }
        }
    }

    private var privacySection: some View {
        Section("Data and consent") {
            hint("Teams caption activation, capture and speaker attribution are enabled by default and can be turned off here. Only record meetings you are permitted to record. Caption correlation runs locally, but your selected AI notes provider may receive the enriched transcript. Captions and correlation reports can contain confidential conversation text.")
            hint("Diagnostic logs contain technical events and counters rather than conversation text. Existing recording and output settings still apply.")
        }
    }

    private var sessionSection: some View {
        Section("Latest completed Teams recording") {
            if let session = stats?.session {
                LabeledContent("Ended", value: session.date.formatted(date: .abbreviated, time: .standard))
                LabeledContent("Verified meeting title", value: session.titleVerified ? "Yes" : "No")
                LabeledContent("Complete AX scans", value: "\(session.complete) / \(session.samples)")
                LabeledContent("Known microphone state", value: "\(session.muteKnown) / \(session.samples)")
                LabeledContent("Unique meeting window", value: "\(session.unique) / \(session.samples)")
                LabeledContent("Caption data available", value: "\(session.captionScans) / \(session.samples) scans")
                LabeledContent("Scans with caption text", value: "\(session.nonempty)")
                LabeledContent("Observed speakers", value: "\(session.speakers)")
                hint("Scan counts are not counts of distinct captions or participants. A meeting still in progress is not included.")
            } else {
                hint(stats == nil ? "Loading diagnostics…" : "No completed Teams session found in the local diagnostic logs.")
            }
            Button("Refresh statistics", action: refresh)
            Button("Open diagnostics folder") {
                let directory = TeamsIntegrationStats.logDirectory
                if FileManager.default.fileExists(atPath: directory.path) {
                    NSWorkspace.shared.open(directory)
                }
            }
            .disabled(!FileManager.default.fileExists(atPath: TeamsIntegrationStats.logDirectory.path))
        }
    }

    private var correlationSection: some View {
        Section("Latest speaker correlation report") {
            if let report = stats?.correlation {
                LabeledContent("Report updated", value: report.date.formatted(date: .abbreviated, time: .standard))
                LabeledContent("Caption observations", value: "\(report.captions)")
                LabeledContent("Named transcript lines", value: "\(report.matched)")
                LabeledContent("Eligible transcript lines", value: "\(report.eligible)")
                LabeledContent("Direct / inferred matches", value: "\(report.direct) / \(report.inferred)")
                LabeledContent("Distinct assigned names", value: "\(report.namedSpeakers)")
                LabeledContent("Known-speaker disagreements", value: "\(report.knownConflicts)")
            } else {
                hint(stats?.correlationStatus ?? "Loading report…")
            }
            hint("This is the newest saved correlation report in the configured output folder. It may belong to an earlier meeting than the recording above. Counts are not an accuracy score.")
        }
    }

    private func refresh() {
        trusted = AXIsProcessTrusted()
        refreshID += 1
    }

    private func hint(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
