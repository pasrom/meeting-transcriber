import Core
import ProtocolGen
import SwiftUI

/// The selected OpenAI-compatible connection's endpoint and API key, with its
/// rarely changed request options (key placement, sampling overrides) in a
/// group closed until opened.
struct OpenAIConnectionSection: View {
    @Bindable var settings: AppSettings
    @ObservedObject var apiKeyDrafts: ProtocolAPIKeyDrafts

    var body: some View {
        Section(.connectionSettings, help: SettingsHelp.openAIConnection) {
            HStack {
                Text(.openAIEndpoint)
                Spacer()
                TextField("", text: $settings.openAIEndpoint, prompt: Text(verbatim: "http://localhost:1234/v1"))
                    .frame(width: MeetingNotesSettingsView.fieldWidth)
                    .accessibilityLabel(.openAIEndpoint)
                    .accessibilityIdentifier(A11yID.openAIEndpointField)
            }
            .settingRow(.openAIEndpoint)

            HStack {
                Text(.openAIAPIKey)
                Spacer()
                DraftTextField(
                    "", value: apiKeyDrafts.savedOpenAI, draft: $apiKeyDrafts.openAI,
                    prompt: MeetingNotesSettingsView.keyPrompt, secure: true,
                ) { key in
                    apiKeyDrafts.commitOpenAI(key, to: settings)
                }
                .frame(width: MeetingNotesSettingsView.fieldWidth)
                .accessibilityLabel(.openAIAPIKey)
                .accessibilityIdentifier(A11yID.openAIAPIKeyField)
            }
            .settingRow(.openAIAPIKey)

            SettingsFoldRows(fold: .connectionOptions, settings: settings, needsAttention: headerNameInvalid) {
                optionRows
            }
        }
    }

    @ViewBuilder
    private var optionRows: some View { // swiftlint:disable:this attributes
        SettingPicker(.openAIAuthentication, selection: $settings.openAIAPIKeyPlacement) {
            ForEach(OpenAIAPIKeyPlacement.allCases, id: \.self) { placement in
                Text(placement.label).tag(placement)
            }
        }

        if settings.openAIAPIKeyPlacement == .customHeader {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(.openAIHeaderName)
                    Spacer()
                    TextField("", text: $settings.openAIAPIKeyHeaderName)
                        .frame(width: MeetingNotesSettingsView.fieldWidth)
                        .multilineTextAlignment(.trailing)
                        .accessibilityLabel(.openAIHeaderName)
                        .accessibilityIdentifier(A11yID.openAIAPIKeyHeaderNameField)
                }
                .settingRow(.openAIHeaderName)
                if headerNameInvalid {
                    Text("Enter a valid HTTP header name. Content-Type, Content-Length, Host and other connection-level headers are reserved.")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .accessibilityIdentifier(A11yID.openAIAPIKeyHeaderNameWarning)
                }
            }
        }

        SamplingOverrideRow(
            parameter: .temperature,
            value: $settings.openAITemperature,
            setting: .openAITemperature,
            valueID: A11yID.openAITemperatureValue,
        )
        SamplingOverrideRow(
            parameter: .topP,
            value: $settings.openAITopP,
            setting: .openAITopP,
            valueID: A11yID.openAITopPValue,
        )
    }

    private var headerNameInvalid: Bool {
        settings.openAIAPIKeyPlacement == .customHeader
            && !OpenAIProtocolGenerator.isValidAPIKeyHeaderName(
                settings.openAIAPIKeyHeaderName.trimmingCharacters(in: .whitespacesAndNewlines),
            )
    }
}

/// One optional sampling override: a toggle that switches it on and, while it
/// is on, a field and stepper for the value. Switching it off clears the value,
/// so the parameter is left out of the request and the server default applies.
private struct SamplingOverrideRow: View {
    let parameter: OpenAISamplingParameter
    @Binding var value: Double?
    let setting: SettingID
    let valueID: String

    var body: some View {
        SettingToggle(setting, isOn: isOverridden)

        if value != nil {
            HStack {
                Text(parameter.label)
                Spacer()
                TextField(parameter.label, value: currentValue, format: .number)
                    .labelsHidden()
                    .frame(width: 60)
                    .multilineTextAlignment(.trailing)
                Stepper(parameter.label, value: currentValue, in: parameter.range, step: 0.05)
                    .labelsHidden()
            }
            // A container element, so the identifier names the row instead
            // of being copied onto the label, field and stepper inside it.
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(valueID)
        }
    }

    private var isOverridden: Binding<Bool> {
        Binding(
            get: { value != nil },
            set: { value = $0 ? OpenAISamplingParameter.initialOverride : nil },
        )
    }

    private var currentValue: Binding<Double> {
        Binding(
            // The row only renders while overridden; the fallback just makes it total.
            get: { value ?? OpenAISamplingParameter.initialOverride },
            set: { value = $0 },
        )
    }
}
