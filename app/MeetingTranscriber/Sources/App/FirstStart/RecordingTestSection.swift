import Core
import SwiftUI

/// The test recording in the welcome window: what it will do, a level per track
/// while it runs, and a verdict per track with the next step after it.
///
/// The rows are the same before, during and after a test and the button comes
/// before what can grow, so nothing moves under the pointer.
struct RecordingTestSection: View {
    let test: RecordingTest
    var announce: (String) -> Void = { AccessibilityNotification.Announcement($0).post() }
    var openPane: (SystemSettingsPane) -> Void = { $0.open() }

    @Environment(\.accessibilityReduceMotion)
    private var reduceMotion
    /// On a small screen the levels, the verdicts and the refusal are below the edge.
    @State private var isScrollPending = false

    var body: some View {
        Section("Test Recording") {
            VStack(alignment: .leading, spacing: 4) {
                Text("Say a few words while we play a short sound. This checks both sides of a call. Nothing is saved.")
                Text("macOS may ask for the microphone and for the audio of other apps.")
                    .foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            startAndProgress
            ForEach(RecordingTest.Track.allCases, id: \.self) { track in
                TrackRow(track: track, phase: test.phase, isRepeated: test.isAppStillSilent, openPane: openPane)
                    .background {
                        if track == RecordingTest.Track.allCases.last, !isRefused { scrollsIntoView }
                    }
            }
            if isRefused {
                Text(Self.refusal)
                    .fixedSize(horizontal: false, vertical: true)
                    .background(scrollsIntoView)
            }
        }
    }

    private var startAndProgress: some View {
        HStack {
            Button(buttonTitle) {
                if test.isRunning { test.cancel() } else { test.start() }
            }
            .accessibilityIdentifier(A11yID.recordingTestButton)
            // The result comes up elsewhere than where VoiceOver is.
            .onChange(of: test.phase) { old, new in
                if let news = Self.announcement(from: old, to: new) { announce(news) }
            }
            .onChange(of: test.isRunning) { isScrollPending = true }
            .onChange(of: isRefused) { _, isRefused in
                if isRefused { isScrollPending = true }
            }
            Text(progress)
                .foregroundStyle(.secondary)
        }
    }

    private var isRefused: Bool {
        test.phase == .refused
    }

    /// Behind the last row.
    private var scrollsIntoView: some View {
        ScrollsRowIntoView(isPending: isScrollPending, animated: !reduceMotion) { isScrollPending = false }
            // Some room under the row, so that it does not look cut off.
            .padding(.bottom, -8)
    }

    private var progress: String {
        switch test.phase {
        case .idle, .finished, .refused: ""
        case .preparing: "Starting\u{2026}"
        case .listening: Self.listening
        }
    }

    /// What VoiceOver says: when to speak, and how a test ended by itself.
    static func announcement(from old: RecordingTest.Phase, to new: RecordingTest.Phase) -> String? {
        switch new {
        case .idle, .preparing:
            nil

        case .listening:
            // The phase changes with every level.
            if case .listening = old { nil } else { listening }

        case let .finished(outcome):
            RecordingTest.Track.allCases.map { "\($0.name): \(outcome[$0].title)." }.joined(separator: " ")

        case .refused:
            refusal
        }
    }

    private static let listening = "Listening. Say a few words."
    private static let refusal = "A recording or live captions are running. Test again when they have ended."

    private var buttonTitle: String {
        switch test.phase {
        case .idle: "Start Test"
        case .preparing, .listening: "Stop Test"
        case .finished, .refused: "Test Again"
        }
    }

    /// Where a level stands on the bar: empty at -80 dBFS, full at 0.
    static func fraction(_ dBFS: Double) -> Double {
        min(max((dBFS + 80) / 80, 0), 1)
    }
}

/// One side of the call: its level while the test listens, else what is known of it.
private struct TrackRow: View {
    let track: RecordingTest.Track
    let phase: RecordingTest.Phase
    let isRepeated: Bool
    let openPane: (SystemSettingsPane) -> Void

    var body: some View {
        if case let .finished(outcome) = phase {
            verdict(outcome[track])
        } else {
            LabeledContent(track.name) { state }
                .frame(minHeight: Self.height)
        }
    }

    /// Fits a verdict, a level and a text alike.
    private static let height = 20.0

    @ViewBuilder private var state: some View {
        if case let .listening(levels) = phase {
            if let level = track == .app ? levels.app : levels.microphone {
                ProgressView(value: RecordingTestSection.fraction(level))
                    .frame(width: 180)
                    .accessibilityLabel(track.name)
                    .accessibilityIdentifier(A11yID.recordingTestLevel(track.identifier))
            } else {
                Text("Not in this test")
            }
        } else {
            Text("Not tested yet")
        }
    }

    private func verdict(_ verdict: TrackVerdict) -> some View {
        let next = verdict.nextStep(for: track, isRepeated: isRepeated)
        return VStack(alignment: .leading, spacing: 6) {
            VStack(alignment: .leading, spacing: 4) {
                LabeledContent(track.name) {
                    Label(verdict.title, systemImage: verdict.symbol)
                        .foregroundStyle(verdict.color)
                }
                .frame(minHeight: Self.height)
                if let next {
                    Text(next.text)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier(A11yID.recordingTestVerdict(track.identifier))
            if let next, !next.panes.isEmpty {
                HStack {
                    ForEach(next.panes, id: \.self) { pane in
                        Button(pane.buttonTitle) { openPane(pane) }
                            .accessibilityIdentifier(A11yID.recordingTestPaneButton(pane.buttonID, track: track.identifier))
                    }
                }
            }
        }
    }
}

private extension SystemSettingsPane {
    var buttonTitle: String {
        switch self {
        case .screenCapture: "Open Audio Permissions\u{2026}"
        case .microphone: "Open Microphone Settings\u{2026}"
        case .accessibility: "Open Accessibility Settings\u{2026}"
        case .sound: "Open Sound Settings\u{2026}"
        }
    }

    var buttonID: String {
        switch self {
        case .screenCapture: "audioPermissions"
        case .microphone: "microphone"
        case .accessibility: "accessibility"
        case .sound: "sound"
        }
    }
}

private extension RecordingTest.Track {
    var name: String {
        switch self {
        case .microphone: "Your microphone"
        case .app: "Audio from other apps"
        }
    }

    var identifier: String {
        switch self {
        case .microphone: "microphone"
        case .app: "app"
        }
    }
}

private extension TrackVerdict {
    var symbol: String {
        switch tone {
        case .good: "checkmark.circle.fill"
        case .bad: "xmark.circle.fill"
        case .neutral: "minus.circle"
        }
    }

    var color: Color {
        switch tone {
        case .good: .green
        case .bad: .red
        case .neutral: .secondary
        }
    }
}
