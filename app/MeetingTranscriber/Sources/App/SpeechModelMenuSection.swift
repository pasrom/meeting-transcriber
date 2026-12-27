import Core
import SpeechProcessing
import SwiftUI

/// What the menu says about the selected engine's speech model.
///
/// Leaves the percentage out on purpose: reading it here would rebuild the menu
/// at every report. `MenuStageProgressUpdater` writes it into the row while the
/// menu is open.
enum SpeechModelMenuStatus: Equatable {
    case downloading
    /// The model is being prepared, which reports no progress.
    case loading
    case failed(reason: String)

    static let downloadingTitle = "Downloading speech model..."
    static let loadingTitle = "Loading speech model..."
    static let failedTitle = "Speech model not ready"

    static func downloadingText(progress: Double) -> String {
        "\(downloadingTitle) \(Int(progress * 100))%"
    }

    /// Nil when there is nothing to say: the model is loaded, or it is not and
    /// loads when it is needed.
    @MainActor
    init?(_ engine: any TranscribingEngine) {
        switch engine.modelState {
        case .downloading:
            self = .downloading

        case .loading:
            self = .loading

        case .loaded:
            return nil

        case .unloaded:
            guard let reason = engine.loadFailureReason else { return nil }
            self = .failed(reason: reason)
        }
    }
}

/// The menu's rows for a speech model on its way or failed. A view of its own,
/// so that a change of the model's state evaluates only this body.
struct SpeechModelMenuSection: View {
    let engine: any TranscribingEngine
    let onRetry: () -> Void

    var body: some View {
        switch SpeechModelMenuStatus(engine) {
        case .downloading:
            row(SpeechModelMenuStatus.downloadingTitle)

        case .loading:
            row(SpeechModelMenuStatus.loadingTitle)

        case let .failed(reason):
            row(SpeechModelMenuStatus.failedTitle)
            row(reason)
            Button {
                onRetry()
            } label: {
                Label("Retry Speech Model", systemImage: "arrow.clockwise")
            }
            .accessibilityIdentifier(A11yID.menuRetrySpeechModel)

        case nil:
            EmptyView()
        }
    }

    private func row(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 4)
    }
}
