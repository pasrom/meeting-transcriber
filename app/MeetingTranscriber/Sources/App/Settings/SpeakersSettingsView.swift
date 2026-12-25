import Core
import Pipeline
import SpeechProcessing
import SwiftUI

/// Identifiable wrapper letting the Known Voices sheet use `.sheet(item:)`.
/// A fresh `id` per presentation means each open carries its own matcher.
private struct KnownVoicesSheetItem: Identifiable {
    let id = UUID()
    let matcher: SpeakerMatcher
}

struct SpeakersSettingsView: View {
    @Bindable var settings: AppSettings
    var recognitionStatsLog: RecognitionStatsLog
    var stageTimingLog: StageTimingLog
    var enrollmentDiarizerFactory: (() -> any DiarizationProvider)?
    var namingDialogActive: Bool
    var pipelineBusy: Bool
    /// Called whenever the user mutates the speakers DB from the Known
    /// Voices sheet (rename / delete / merge). Used to refresh
    /// `PipelineQueue.knownSpeakerNames` so the next naming dialog sees
    /// up-to-date chips. Optional — tests and the parent that doesn't
    /// own a PipelineQueue can omit.
    var onSpeakerMutate: (() -> Void)?
    var matcherFactory: () -> SpeakerMatcher = { SpeakerMatcher() }

    /// Holds the lazily-created matcher while the Known Voices sheet is up.
    /// `SpeakerMatcher.init` reads + decodes speakers.json, so it must not run
    /// per body re-evaluation — it's built on tap. Drives the sheet via
    /// `.sheet(item:)` rather than `isPresented` + `if let`: item-presentation
    /// fires only once the matcher exists and hands it in unwrapped, avoiding
    /// the SwiftUI race where the first present snapshots a still-nil matcher
    /// and shows an empty window (worked only on the second tap).
    @State private var knownVoicesSheet: KnownVoicesSheetItem?
    // Read only through `$experimentalTuningExpanded` below. Built with Xcode 27,
    // `swiftlint analyze` no longer sees a reference made through the projected
    // value and reports the property as unused.
    // swiftlint:disable:next unused_declaration
    @State private var experimentalTuningExpanded = false

    var body: some View {
        Form {
            diarizationSection
                .recordOnlyDisabled(settings.recordOnly)

            speakerNamingSection

            if !settings.noMic {
                Section(.speakerIdentity) {
                    HStack {
                        Text(.micName)
                        Spacer()
                        TextField("Me", text: $settings.micName)
                            .frame(width: 160)
                            .multilineTextAlignment(.trailing)
                            .accessibilityIdentifier(A11yID.micNameField)
                    }
                    Text("Your name for dual-source mode.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .recordOnlyDisabled(settings.recordOnly)
            }

            Section(.knownVoices) {
                SettingButton(.knownVoices) {
                    knownVoicesSheet = KnownVoicesSheetItem(matcher: matcherFactory())
                }
                Text("Rename, delete, or merge entries in your speaker DB.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            RecognitionStatsView(log: recognitionStatsLog)

            ProcessingStatsView(log: stageTimingLog)
        }
        .formStyle(.grouped)
        .sheet(item: $knownVoicesSheet) { item in
            KnownVoicesView(
                matcher: item.matcher,
                diarizerFactory: enrollmentDiarizerFactory,
                namingDialogActive: namingDialogActive,
                pipelineBusy: pipelineBusy,
                onMutate: onSpeakerMutate,
            )
        }
    }

    // MARK: - Diarization Section

    /// Hint under the mode picker. The cap holds per diarized input, not per
    /// meeting: a dual-source recording diarizes the app track and the
    /// microphone track separately and merges the results. With "No
    /// Microphone" set, or for an imported file, there is one input.
    static func speakerCapHint(for mode: DiarizerMode) -> String {
        "\(mode.shortLabel) supports up to \(mode.speakerCap) speakers per input. "
            + "A call recorded with your microphone has two inputs, the call audio and the microphone, each with this limit. "
            + "Offline mode has no such limit when it detects the count itself; switch to it for meetings with more participants."
    }

    private var diarizationSection: some View {
        Section(.diarization) {
            SettingToggle(.diarization, isOn: $settings.diarize)
            if settings.diarize {
                diarizationModePicker
                if settings.diarizerMode != .offline {
                    Label(Self.speakerCapHint(for: settings.diarizerMode), systemImage: "info.circle")
                        .foregroundStyle(.secondary)
                        .font(.caption)
                }
                if settings.diarizerMode == .offline {
                    speakerRangeMenus
                    experimentalTuningDisclosure
                }
            }
        }
    }

    // MARK: - Speaker Naming Section

    /// Only shown with diarization on: without it no job waits for naming.
    @ViewBuilder private var speakerNamingSection: some View {
        if settings.diarize {
            Section(.speakerNaming) {
                SettingToggle(.autoOpenSpeakerNaming, isOn: $settings.autoOpenSpeakerNaming)
                Text("When off, a notification says a meeting is waiting, and you name speakers from the menu bar (Name Speakers...).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                SettingPicker(.staleNamingTimeout, selection: $settings.staleNamingTimeout) {
                    ForEach(StaleNamingTimeout.allCases) { timeout in
                        Text(timeout.label).tag(timeout)
                    }
                }
                .pickerStyle(.menu)
                Text(settings.staleNamingTimeout.caption)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                // A waiting meeting keeps `PipelineController.canReplaceQueue`
                // false, so these changes wait for it; with "Forever" nothing
                // else bounds that wait.
                Text(
                    "While a meeting waits for names, changes to the transcription engine, diarization or output folder "
                        + "apply to new meetings only after it is named or skipped, or after the app restarts.",
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .recordOnlyDisabled(settings.recordOnly)
        }
    }

    private var diarizationModePicker: some View {
        SettingPicker(.diarizer, selection: $settings.diarizerMode) {
            ForEach(DiarizerMode.allCases, id: \.self) { mode in
                Text(mode.label).tag(mode)
            }
        }
        .pickerStyle(.segmented)
    }

    static let speakerRangeHint =
        "With both on Any, the count is detected. A minimum or a maximum steps in when the detected count falls outside it, "
            + "and a maximum can now and then raise a result that looked in range up to the maximum. "
            + "The same value in both forces exactly that many speakers (and over-splits a smaller meeting)."

    /// Offline only: Sortformer and Nemotron 3 count speakers themselves and
    /// ignore the range, so the menus are not shown for them, and the stored
    /// range is left as it is for when Offline is picked again.
    @ViewBuilder private var speakerRangeMenus: some View {
        SpeakerBoundPicker(
            title: SettingID.minSpeakers.name, selection: $settings.speakerRange.minBound, cap: DiarizerMode.offline.speakerCap,
        )
        .accessibilityIdentifier(A11yID.minSpeakersPicker)
        SpeakerBoundPicker(
            title: SettingID.maxSpeakers.name, selection: $settings.speakerRange.maxBound, cap: DiarizerMode.offline.speakerCap,
        )
        .accessibilityIdentifier(A11yID.maxSpeakersPicker)
        Label(Self.speakerRangeHint, systemImage: "info.circle")
            .foregroundStyle(.secondary)
            .font(.caption)
    }

    // MARK: - Experimental Tuning

    private var experimentalTuningDisclosure: some View {
        DisclosureGroup(isExpanded: $experimentalTuningExpanded) {
            tuningDisclosureBody
        } label: {
            tuningDisclosureLabel
        }
    }

    private var tuningDisclosureLabel: some View {
        HStack(spacing: 4) {
            // Not on the group: its controls would report it.
            Text("Experimental: Diarization Tuning")
                .accessibilityIdentifier(A11yID.experimentalTuningDisclosure)
            if !settings.diarizerTuningIsAllDefaults {
                Circle()
                    .fill(Color.orange)
                    .frame(width: 6, height: 6)
                    .accessibilityLabel("Non-default tuning active")
            }
        }
    }

    private var tuningDisclosureBody: some View {
        VStack(alignment: .leading, spacing: 12) {
            tuningWarningBanner
            TuningSliderRow(knob: .clusterThreshold, value: $settings.clusterThreshold)
            TuningSliderRow(knob: .warmStartFa, value: $settings.warmStartFa)
            TuningSliderRow(knob: .warmStartFb, value: $settings.warmStartFb)
            TuningSliderRow(knob: .minSegmentDuration, value: $settings.minSegmentDurationSeconds)
            HStack {
                SettingToggle(.excludeOverlap, isOn: $settings.excludeOverlap)
                HelpBadge(
                    text: "When enabled, frames with multiple active speakers are masked out during embedding extraction.",
                )
                Spacer()
            }
            Button("Reset to defaults") {
                settings.resetDiarizerTuning()
            }
            .disabled(settings.diarizerTuningIsAllDefaults)
            .accessibilityIdentifier(A11yID.diarizerTuningResetButton)
        }
        .padding(.top, 4)
    }

    private var tuningWarningBanner: some View {
        Label(
            "Changing these values may degrade diarization quality. Use with caution and reset if unsure.",
            systemImage: "exclamationmark.triangle.fill",
        )
        .foregroundColor(.red)
        .font(.caption)
        .padding(.vertical, 4)
    }
}

// MARK: - Tuning slider helpers

/// Static description of a single experimental tuning knob — keeps the
/// per-knob configuration (range, step, format, label, help text) out of
/// the SwiftUI body so it stays easy to read and lint-friendly.
private struct TuningKnob {
    let setting: SettingID
    let range: ClosedRange<Double>
    let step: Double
    let format: String
    let suffix: String
    let help: String

    static let clusterThreshold = Self(
        setting: .clusterThreshold,
        range: 0.0 ... 1.0,
        step: 0.05,
        format: "%.2f",
        suffix: "",
        help: "Cosine-similarity threshold for merging speaker embeddings. Higher values split speakers more aggressively (more speakers detected).",
    )

    static let warmStartFa = Self(
        setting: .warmStartFa,
        range: 0.0 ... 1.0,
        step: 0.01,
        format: "%.2f",
        suffix: "",
        help: "VBx warm-start Fa controls clustering precision. Increasing it tightens speaker boundaries.",
    )

    static let warmStartFb = Self(
        setting: .warmStartFb,
        range: 0.0 ... 2.0,
        step: 0.05,
        format: "%.2f",
        suffix: "",
        help: "VBx warm-start Fb controls clustering recall. Increasing it merges similar speakers more readily.",
    )

    static let minSegmentDuration = Self(
        setting: .minSegmentDuration,
        range: 0.0 ... 5.0,
        step: 0.1,
        format: "%.1f",
        suffix: "s",
        help: "Discard speaker turns shorter than this duration from the result. 0 s keeps short turns, "
            + "which finds more overlapping speech. Speaker embeddings still need about 2 s of a speaker's "
            + "speech in a 10 s window, whatever this is set to.",
    )
}

private struct TuningSliderRow: View {
    let knob: TuningKnob
    @Binding var value: Double

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(knob.setting)
                HelpBadge(text: knob.help)
                Spacer()
                Text("\(String(format: knob.format, value))\(knob.suffix)")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            Slider(value: $value, in: knob.range, step: knob.step)
                .accessibilityIdentifier(knob.setting.id)
        }
    }
}
