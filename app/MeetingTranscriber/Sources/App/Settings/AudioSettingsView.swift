import AVFoundation
import Core
import SwiftUI

struct AudioSettingsView: View {
    @Bindable var settings: AppSettings
    /// Handed in by a test; the row makes its own.
    var shortcutCapture: MicMuteHotkeyCapture?
    @State private var audioDevices: [(id: String, name: String)] = []

    var body: some View {
        Form {
            RecordOnlyHint(settings: settings, tab: .audio)

            Section(.microphone) {
                SettingToggle(.noMicrophone, isOn: $settings.noMic)

                microphoneRows
                    .rowDisabled(settings.noMic)
            }

            EchoSection(settings: settings)

            SilentCaptureSection(settings: settings)
        }
        .formStyle(.grouped)
    }

    @ViewBuilder private var microphoneRows: some View {
        SettingPicker(.microphone, selection: $settings.micDeviceUID) {
            Text("System Default").tag("")
            ForEach(audioDevices, id: \.id) { device in
                Text(device.name).tag(device.id)
            }
        }
        .onAppear { refreshAudioDevices() }

        SettingToggle(.startRecordingsMicMuted, isOn: $settings.startRecordingsMicMuted)
            .help("Your voice stays out of app recordings until you unmute.")
        // In view rather than in the tooltip: whoever relies on the switch has to know.
        Text("Microphone-only recordings always start unmuted.")
            .font(.caption)
            .foregroundStyle(.secondary)
            .accessibilityIdentifier(A11yID.micOnlyStartsUnmutedNote)

        MicMuteHotkeyRow(hotkey: $settings.micMuteHotkey, capture: shortcutCapture)

        HelpfulToggle(
            .boostQuietBuiltInMic,
            help: SettingsHelp.boostQuietBuiltInMic,
            isOn: $settings.boostQuietBuiltInMic,
        )
    }

    private func refreshAudioDevices() {
        let session = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external],
            mediaType: .audio,
            position: .unspecified,
        )
        audioDevices = session.devices.map { (id: $0.uniqueID, name: $0.localizedName) }
    }
}

/// Away from every slider: a threshold row reading as if it tuned the echo
/// removal is exactly the knob this feature refuses to have.
private struct EchoSection: View {
    @Bindable var settings: AppSettings

    var body: some View {
        Section(.echo) {
            HStack(spacing: 4) {
                Text(.echoRemoval)
                    .accessibilityHidden(true)
                HelpBadge(text: SettingsHelp.echoRemoval)
                Spacer()
                Picker(SettingID.echoRemoval.name, selection: $settings.echoRemoval) {
                    ForEach(EchoRemoval.allCases) { choice in
                        Text(choice.label).tag(choice)
                    }
                }
                .labelsHidden()
                .fixedSize()
                .accessibilityIdentifier(A11yID.echoRemovalPicker)
            }
            .settingRow(.echoRemoval)
        }
    }
}

/// What the app does about a channel that delivers nothing.
private struct SilentCaptureSection: View {
    @Bindable var settings: AppSettings

    var body: some View {
        Section(.silentCapture) {
            HelpfulToggle(
                .silentChannelIndicator,
                help: SettingsHelp.silentCaptureChannel,
                isOn: $settings.perChannelIndicatorEnabled,
            )

            // Usable whether or not the toggle above is on. The toggle decides
            // whether the menu bar turns red; this number decides how long a
            // channel must be failing before you are told about it, and that
            // reporting happens either way. Tying it to the toggle left a
            // setting that still applied and could no longer be changed.
            HStack {
                Text(.silenceWarningDelay)
                HelpBadge(text: SettingsHelp.asymmetricSilenceWarning)
                Slider(
                    value: $settings.asymmetricSilenceWarningSeconds,
                    in: 30 ... 300,
                    step: 10,
                )
                .accessibilityIdentifier(A11yID.silenceWarningDelaySlider)
                Text("\(Int(settings.asymmetricSilenceWarningSeconds))s")
                    .monospacedDigit()
                    .frame(width: 40)
            }
            .settingRow(.silenceWarningDelay)

            SettingsFoldRows(fold: .captureRepair, settings: settings) {
                HelpfulToggle(
                    .silentTrackWatchdog,
                    help: SettingsHelp.silentTrackWatchdog,
                    isOn: $settings.silentTrackWatchdogEnabled,
                )
            }
        }
    }
}
