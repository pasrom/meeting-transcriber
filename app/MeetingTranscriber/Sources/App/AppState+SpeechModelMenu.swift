/// What the menu needs of the speech model, here and not in the scene so that a
/// test can reach it.
extension AppState {
    /// Observes menu tracking from now on, for as long as it is kept.
    func makeMenuProgressUpdater() -> MenuStageProgressUpdater {
        let updater = MenuStageProgressUpdater()
        updater.observe(
            queueProvider: { [weak self] in self?.pipelineQueue },
            engineProvider: { [weak self] in self?.engines.activeTranscriptionEngine },
        )
        return updater
    }

    func retrySpeechModel() {
        Task { await engines.retryModelLoad() }
    }
}
