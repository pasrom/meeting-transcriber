import AVFoundation
import Core
import SwiftUI

struct AudioSettingsView: View {
    @Bindable var settings: AppSettings
    @State private var audioDevices: [(id: String, name: String)] = []

    var body: some View {
        Form {
            Section(.microphone) {
                SettingToggle(.noMicrophone, isOn: $settings.noMic)

                if !settings.noMic {
                    SettingPicker(.microphone, selection: $settings.micDeviceUID) {
                        Text("System Default").tag("")
                        ForEach(audioDevices, id: \.id) { device in
                            Text(device.name).tag(device.id)
                        }
                    }
                    .onAppear { refreshAudioDevices() }

                    SettingToggle(.startRecordingsMicMuted, isOn: $settings.startRecordingsMicMuted)
                        .help("Your voice stays out of app recordings until you unmute. Microphone-only recordings always start unmuted.")

                    MicMuteHotkeyRow(hotkey: $settings.micMuteHotkey)

                    HelpfulToggle(
                        .boostQuietBuiltInMic,
                        help: SettingsHelp.boostQuietBuiltInMic,
                        isOn: $settings.boostQuietBuiltInMic,
                    )
                }
            }

            VoiceActivityDetectionSection(settings: settings)

            EchoSection(settings: settings)

            PerChannelIndicatorSection(settings: settings)
        }
        .formStyle(.grouped)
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

private struct VoiceActivityDetectionSection: View {
    @Bindable var settings: AppSettings

    var body: some View {
        Section(.voiceActivityDetection) {
            HelpfulToggle(
                .voiceActivityDetection,
                help: SettingsHelp.vad,
                isOn: $settings.vadEnabled,
            )

            if settings.vadEnabled {
                HStack {
                    Text("\(SettingID.voiceActivityThreshold.name):")
                    Slider(value: $settings.vadThreshold, in: 0.3 ... 0.9, step: 0.05)
                        .accessibilityIdentifier(A11yID.vadThresholdSlider)
                    Text(String(format: "%.2f", settings.vadThreshold))
                        .monospacedDigit()
                        .frame(width: 35)
                }
            }
        }
        .recordOnlyDisabled(settings.recordOnly)
    }
}

/// Its own section rather than a row inside the VAD one: the VAD threshold
/// slider sits directly under whatever shares that section, and a threshold
/// row reading as if it tuned the echo removal is exactly the knob this
/// feature refuses to have.
private struct EchoSection: View {
    @Bindable var settings: AppSettings

    var body: some View {
        Section(.echo) {
            HelpfulToggle(
                .echoCancellation,
                help: SettingsHelp.echoCancellation,
                isOn: $settings.echoCancellationEnabled,
            )

            HelpfulToggle(
                .echoDedup,
                help: SettingsHelp.echoDedup,
                isOn: $settings.echoDedupEnabled,
            )
            // Disabled rather than hidden while cancellation is on. The two
            // remedies do not compose, so this one would not run; a switch
            // that is on and does nothing is worse than one that is visibly
            // unavailable, and hiding it would leave a stored setting nobody
            // can see or change.
            .disabled(settings.echoCancellationEnabled)
        }
        .recordOnlyDisabled(settings.recordOnly)
    }
}

private struct PerChannelIndicatorSection: View {
    @Bindable var settings: AppSettings

    var body: some View {
        Section(.perChannelIndicator) {
            HelpfulToggle(
                .silentChannelIndicator,
                help: SettingsHelp.silentCaptureChannel,
                isOn: $settings.perChannelIndicatorEnabled,
            )

            // Next to the indicator because it acts on the same failure the
            // indicator shows: an app channel delivering only zeros.
            HelpfulToggle(
                .silentTrackWatchdog,
                help: SettingsHelp.silentTrackWatchdog,
                isOn: $settings.silentTrackWatchdogEnabled,
            )

            // Shown whether or not the toggle above is on. The toggle decides
            // whether the menu bar turns red; this number decides how long a
            // channel must be failing before you are told about it, and that
            // reporting happens either way. Hiding it with the toggle left a
            // setting that still applied and could no longer be seen or changed.
            HStack {
                Text("\(SettingID.silenceWarningDelay.name):")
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
        }
    }
}
