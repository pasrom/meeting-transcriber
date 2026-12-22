import Core

/// When `ParakeetEngine` takes a new checkpoint. A switch asked for while a
/// decode is under way, including one still waiting for its model to load, is
/// held until the last decode ends: that decode finishes on the checkpoint it
/// started with. A job of several decodes is held together one level up, by
/// `EngineController`, which asks only once no work uses the engine. Releasing
/// at once would drop a load in flight and fail the job waiting on it with
/// `modelNotLoaded`. Each call returns true when the engine's checkpoint has
/// just changed, so the engine releases the other one's model.
struct ParakeetCheckpointSwitch: Sendable {
    private(set) var current: ParakeetModelSetting = .v3
    private var requested: ParakeetModelSetting = .v3
    private var activeDecodes = 0

    mutating func request(_ version: ParakeetModelSetting) -> Bool {
        requested = version
        return adoptIfIdle()
    }

    mutating func beginDecode() {
        activeDecodes += 1
    }

    mutating func endDecode() -> Bool {
        activeDecodes -= 1
        return adoptIfIdle()
    }

    private mutating func adoptIfIdle() -> Bool {
        guard activeDecodes == 0, requested != current else { return false }
        current = requested
        return true
    }
}
