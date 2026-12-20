import Core

// A menu for one speaker bound: "Any", then each count up to the mode's cap.
import SwiftUI

/// One bound of a `SpeakerCountRange` as a menu: "Any" (no bound), then 1 up
/// to `cap`.
///
/// A menu rather than a stepper because each pick is one explicit intent. A
/// stepper reaches a value through every value in between, and with the bounds
/// coupled (`withMin`/`withMax`) the maximum's first step up from "Any" is 1,
/// which pulled a minimum of 10 down to 1 before the user got near the 14 they
/// wanted.
struct SpeakerBoundPicker: View {
    let title: String
    @Binding var selection: Int?
    let cap: Int

    var body: some View {
        Picker(title, selection: $selection) {
            Text("Any").tag(Int?.none)
            Divider()
            ForEach(1 ... max(1, cap), id: \.self) { count in
                Text(String(count)).tag(Int?.some(count))
            }
        }
        .pickerStyle(.menu)
    }
}

extension Binding where Value == SpeakerCountRange {
    /// The minimum for a `SpeakerBoundPicker`, written through `withMin`.
    var minBound: Binding<Int?> {
        Binding<Int?>(
            get: { wrappedValue.min },
            set: { wrappedValue = wrappedValue.withMin($0) },
        )
    }

    /// The maximum for a `SpeakerBoundPicker`, written through `withMax`.
    var maxBound: Binding<Int?> {
        Binding<Int?>(
            get: { wrappedValue.max },
            set: { wrappedValue = wrappedValue.withMax($0) },
        )
    }
}
