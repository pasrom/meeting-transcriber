import Core
import SwiftUI

/// What the speech models take: memory while nothing is transcribed, and disk
/// space for WhisperKit models earlier builds left in `Documents`.
struct ModelStorageSection: View {
    @Bindable var settings: AppSettings
    let legacyModels: LegacyWhisperModelsState?

    var body: some View {
        Section(.modelStorage) {
            SettingToggle(.unloadModelsWhenIdle, isOn: $settings.unloadModelsWhenIdle)
                .help(
                    "Free transcription model memory while waiting for meetings. "
                        + "Models load automatically for processing; live captions keep the models they need.",
                )
                .recordOnlyDisabled(settings.recordOnly)
                // Off loads the model, which may be the one whose old copy is
                // on its way to the Trash.
                .disabled(legacyModels?.isRemoving == true)

            if let legacyModels {
                LegacyWhisperModelsRows(state: legacyModels)
            }
        }
    }
}

/// The leftovers matter whichever engine is picked, and record-only mode does
/// not make them any smaller, so these rows are never dimmed by it. One
/// checkbox per variant and nothing ticked up front: only the user can know
/// whether another app still uses a copy. Shown only while there is something
/// to remove or to explain.
private struct LegacyWhisperModelsRows: View {
    let state: LegacyWhisperModelsState

    var body: some View {
        if state.isVisible {
            if !state.models.isEmpty {
                Text(state.summary)
                Text(LegacyWhisperModelInventory.sharedFolderNote)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                toggles
                trashRow
            }
            if let scanProblem = state.scanProblem {
                Text(scanProblem)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            if let failureMessage = state.failureMessage {
                Text(failureMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
    }

    /// Addressed by row index, like the other per-row controls (`A11yID`).
    private var toggles: some View {
        ForEach(Array(state.models.enumerated()), id: \.element.variant) { index, model in
            Toggle(LegacyWhisperModelInventory.rowLabel(model), isOn: Binding(
                get: { state.isSelected(model.variant) },
                set: { state.setSelected(model.variant, $0) },
            ))
            .toggleStyle(.checkbox)
            .disabled(state.isRemoving)
            .accessibilityIdentifier(A11yID.legacyWhisperModelToggle(index))
        }
    }

    private var trashRow: some View {
        HStack {
            Spacer()
            SettingButton(.leftoverWhisperKitModels) { state.isConfirming = true }
                .disabled(state.selection.isEmpty || state.isRemoving)
        }
        .confirmationDialog("Move old models to the Trash?", isPresented: Bindable(state).isConfirming) {
            Button("Move to Trash", role: .destructive) {
                Task { await state.moveSelectedToTrash() }
            }
        } message: {
            Text(state.confirmationMessage)
        }
    }
}
