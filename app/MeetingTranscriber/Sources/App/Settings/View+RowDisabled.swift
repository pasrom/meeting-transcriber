import SwiftUI

extension View {
    /// `disabled` for a settings row, label included. In a grouped form macOS
    /// dims only the control of a disabled row, so it still reads as usable.
    func rowDisabled(_ disabled: Bool) -> some View {
        self.disabled(disabled).opacity(disabled ? 0.5 : 1)
    }
}
