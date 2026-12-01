import AudioTapLib
import AVFoundation
import SwiftUI

struct AudioSettingsView: View {
    @Bindable var settings: AppSettings
    @State private var audioDevices: [(id: String, name: String)] = []
    @State private var rankedDevices: [RankedMicDevice] = []
    @State private var catalogGeneration = 0
    @State private var catalogLoaded = false

    var body: some View {
        Form {
            Section("Microphone") {
                Toggle("No Microphone (app audio only)", isOn: $settings.noMic)

                microphoneControls
            }
            .onAppear { refreshAudioDevices() }

            VoiceActivityDetectionSection(settings: settings)

            EchoSection(settings: settings)

            PerChannelIndicatorSection(settings: settings)
        }
        .formStyle(.grouped)
    }

    @ViewBuilder private var microphoneControls: some View {
        if !settings.noMic {
            Toggle("Use microphone priority", isOn: $settings.micDevicePriorityEnabled)
                .accessibilityIdentifier(A11yID.micPriorityToggle)
                .disabled(!catalogLoaded && !settings.micDevicePriorityEnabled)
                .onChange(of: settings.micDevicePriorityEnabled) { _, enabled in
                    if enabled && settings.micDevicePriority == nil {
                        let selected = settings.micDeviceUID
                        settings.micDevicePriority = rankedDevices.contains { $0.uid == selected }
                            ? [selected] : []
                    }
                }

            if settings.micDevicePriorityEnabled {
                MicPriorityControls(priority: Binding(
                    get: { settings.micDevicePriority ?? [] },
                    set: { settings.micDevicePriority = $0 },
                ), devices: rankedDevices, refresh: refreshAudioDevices)
            } else {
                Picker("Microphone", selection: $settings.micDeviceUID) {
                    Text("System Default").tag("")
                    ForEach(audioDevices, id: \.id) { device in
                        Text(device.name).tag(device.id)
                    }
                }
            }

            Toggle("Start Recordings with Mic Muted", isOn: $settings.startRecordingsMicMuted)
                .accessibilityIdentifier(A11yID.startRecordingsMicMutedToggle)
                .help("Your voice stays out of app recordings until you unmute. Microphone-only recordings always start unmuted.")
            MicMuteHotkeyRow(hotkey: $settings.micMuteHotkey)
        }
    }

    private func refreshAudioDevices() {
        let session = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external],
            mediaType: .audio,
            position: .unspecified,
        )
        audioDevices = session.devices.map { (id: $0.uniqueID, name: $0.localizedName) }
        catalogLoaded = false
        catalogGeneration += 1
        let generation = catalogGeneration
        Task {
            let devices = await Task.detached { RankedMicDevice.available() }.value
            guard generation == catalogGeneration else { return }
            rankedDevices = devices
            catalogLoaded = true
        }
    }
}

/// Independent of discovery and persistence so it can be hosted without audio.
struct MicPriorityControls: View {
    @Binding var priority: [String]
    let devices: [RankedMicDevice]
    let refresh: () -> Void
    @State private var deviceToAdd = ""

    var body: some View {
        Text("Only listed built-in or USB microphones can be used, in order. Bluetooth and System Default are not used.")
            .font(.caption)
            .foregroundStyle(.secondary)
        ForEach(Array(priority.enumerated()), id: \.offset) { index, uid in
            let name = devices.first { $0.uid == uid }?.name ?? "\(uid) (disconnected)"
            HStack {
                Text("\(index + 1). \(name)")
                Spacer()
                Button("Move up") { move(uid, by: -1) }
                    .disabled(index == 0)
                    .accessibilityLabel("Move \(name) up")
                    .accessibilityIdentifier(A11yID.micPriorityUp(index))
                Button("Move down") { move(uid, by: 1) }
                    .disabled(index == priority.count - 1)
                    .accessibilityLabel("Move \(name) down")
                    .accessibilityIdentifier(A11yID.micPriorityDown(index))
                Button("Remove") {
                    if let current = priority.firstIndex(of: uid) { priority.remove(at: current) }
                }
                .accessibilityLabel("Remove \(name)")
                .accessibilityIdentifier(A11yID.micPriorityRemove(index))
            }
        }
        HStack {
            Picker("Add microphone", selection: $deviceToAdd) {
                Text("Select a microphone").tag("")
                ForEach(devices.filter { !priority.contains($0.uid) }, id: \.uid) { device in
                    Text(device.name).tag(device.uid)
                }
            }
            .accessibilityIdentifier(A11yID.micPriorityPicker)
            Button("Add") {
                guard !deviceToAdd.isEmpty, !priority.contains(deviceToAdd),
                      devices.contains(where: { $0.uid == deviceToAdd }) else { return }
                priority.append(deviceToAdd)
                deviceToAdd = ""
            }
            .disabled(deviceToAdd.isEmpty || priority.contains(deviceToAdd)
                || !devices.contains { $0.uid == deviceToAdd })
            .accessibilityIdentifier(A11yID.micPriorityAdd)
            Button("Refresh") {
                refresh()
                deviceToAdd = ""
            }
            .help("Refresh available microphones")
            .accessibilityIdentifier(A11yID.micPriorityRefresh)
        }
        if priority.isEmpty {
            Text("No microphones listed. Microphone capture cannot start in priority mode.")
                .foregroundStyle(.secondary)
        }
    }

    private func move(_ uid: String, by offset: Int) {
        guard let current = priority.firstIndex(of: uid) else { return }
        let target = current + offset
        guard priority.indices.contains(target) else { return }
        priority.swapAt(current, target)
    }
}

private struct VoiceActivityDetectionSection: View {
    @Bindable var settings: AppSettings

    var body: some View {
        Section("Voice Activity Detection") {
            HelpfulToggle(
                title: "Voice Activity Detection (VAD)",
                help: SettingsHelp.vad,
                isOn: $settings.vadEnabled,
            )

            if settings.vadEnabled {
                HStack {
                    Text("Threshold:")
                    Slider(value: $settings.vadThreshold, in: 0.3 ... 0.9, step: 0.05)
                    Text(String(format: "%.2f", settings.vadThreshold))
                        .monospacedDigit()
                        .frame(width: 35)
                }
            }
        }
        .accessibilityIdentifier(A11yID.vadSection)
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
        Section("Echo") {
            HelpfulToggle(
                title: "Remove echoed remote speech from the microphone audio",
                help: SettingsHelp.echoCancellation,
                isOn: $settings.echoCancellationEnabled,
            )
            .accessibilityIdentifier(A11yID.echoCancellationToggle)

            HelpfulToggle(
                title: "Remove echoed remote speech from the transcript",
                help: SettingsHelp.echoDedup,
                isOn: $settings.echoDedupEnabled,
            )
            .accessibilityIdentifier(A11yID.echoDedupToggle)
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
        Section("Per-Channel Indicator") {
            HelpfulToggle(
                title: "Detect Silent Capture Channel",
                help: SettingsHelp.silentCaptureChannel,
                isOn: $settings.perChannelIndicatorEnabled,
            )

            // Next to the indicator because it acts on the same failure the
            // indicator shows: an app channel delivering only zeros.
            HelpfulToggle(
                title: "Rebuild a Silent App-Audio Capture",
                help: SettingsHelp.silentTrackWatchdog,
                isOn: $settings.silentTrackWatchdogEnabled,
            )
            .accessibilityIdentifier(A11yID.silentTrackWatchdogToggle)

            // Shown whether or not the toggle above is on. The toggle decides
            // whether the menu bar turns red; this number decides how long a
            // channel must be failing before you are told about it, and that
            // reporting happens either way. Hiding it with the toggle left a
            // setting that still applied and could no longer be seen or changed.
            HStack {
                Text("Warn after:")
                HelpBadge(text: SettingsHelp.asymmetricSilenceWarning)
                Slider(
                    value: $settings.asymmetricSilenceWarningSeconds,
                    in: 30 ... 300,
                    step: 10,
                )
                Text("\(Int(settings.asymmetricSilenceWarningSeconds))s")
                    .monospacedDigit()
                    .frame(width: 40)
            }
        }
        .accessibilityIdentifier(A11yID.channelIndicatorSection)
    }
}
