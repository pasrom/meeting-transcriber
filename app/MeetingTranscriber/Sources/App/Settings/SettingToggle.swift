import Core
import SwiftUI

// The controls of a Settings row, taking their name and accessibility
// identifier from the setting's catalog entry (`SettingID`), so that the two
// cannot be set apart from it or from each other.

struct SettingToggle: View {
    let setting: SettingID
    @Binding var isOn: Bool

    init(_ setting: SettingID, isOn: Binding<Bool>) {
        self.setting = setting
        _isOn = isOn
    }

    var body: some View {
        Toggle(setting.name, isOn: $isOn)
            .accessibilityIdentifier(setting.id)
            .settingRow(setting)
    }
}

struct SettingPicker<Value: Hashable, Options: View>: View {
    let setting: SettingID
    @Binding var selection: Value
    let options: Options

    init(_ setting: SettingID, selection: Binding<Value>, @ViewBuilder options: () -> Options) {
        self.setting = setting
        _selection = selection
        self.options = options()
    }

    var body: some View {
        Picker(setting.name, selection: $selection) { options }
            .accessibilityIdentifier(setting.id)
            .settingRow(setting)
    }
}

struct SettingButton: View {
    let setting: SettingID
    let action: () -> Void

    init(_ setting: SettingID, action: @escaping () -> Void) {
        self.setting = setting
        self.action = action
    }

    var body: some View {
        Button(setting.name, action: action)
            .accessibilityIdentifier(setting.id)
            .settingRow(setting)
    }
}

extension Text {
    /// The name of a setting whose row has its label beside the control.
    init(_ setting: SettingID) {
        self.init(verbatim: setting.name)
    }
}

extension View {
    /// For a field or stepper whose name is a text beside it: VoiceOver reads
    /// that as an element of its own and the control without a name.
    func accessibilityLabel(_ setting: SettingID) -> some View {
        accessibilityLabel(Text(setting))
    }
}
