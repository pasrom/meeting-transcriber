import Foundation

/// The model load's retry loop. Its own file because the engine's is at the
/// length limit.
extension WhisperKitEngine {
    package func loadModel() async {
        try? await loadModel(untilCancelled: false)
    }

    /// The load, retried while the model asked for moved on during a pass.
    ///
    /// `untilCancelled` is the transcription path's mode (`ensureModel`). Its
    /// first pass is started or joined even by a caller already cancelled, so
    /// the load is under way for the next job, but the caller stops waiting as
    /// soon as it is cancelled and throws `CancellationError`. Every other
    /// caller waits for the passes to end, and one already cancelled starts
    /// nothing. Either way a cancelled caller starts no further pass: the pass
    /// running is shared and runs to its end in `SingleFlight`, but the retry
    /// is this caller's own; any other caller still waiting runs its own.
    func loadModel(untilCancelled: Bool) async throws {
        let generation = modelGeneration
        // Two decisions recorded here so they are not re-derived. The general form
        // would be a named `loadedVariant`, with readiness defined as
        // `loadedVariant == modelVariant`, which states the invariant directly and
        // needs no outcome at all; it also redefines `modelState` from "some model is
        // loaded" to "the requested one is", and that is protocol surface, `/state`
        // surface and awaited by an e2e script. Too expensive for this defect.
        //
        // Visible while this runs: between the reconcile dropping the superseded pipe
        // and the next pass setting `.loading`, the engine reports `.unloaded` and
        // Settings offers "Load Model" for a few main-actor turns. Harmless today
        // (nothing waits on "no longer loading"), but a driver written against that
        // phase would read it as a finished failure.
        //
        // And the retry sits here rather than in `ensureModel`, although only that
        // caller needs a model, so the Settings button and the status line are right
        // too. The cost: a superseded launch preload holds its slot in the serial
        // model warm-up queue for the whole chain, delaying the live-caption warm-up
        // by one load (2.5 to 3.5 s warm). Releasing the gate between passes would
        // bring back the concurrent CoreML peak that queue exists to prevent.
        var passes = 0
        while true {
            // The chain is unbounded by design, so a cancelled caller has to be
            // able to stop it. Nothing below checks cancellation: the CoreML init
            // is not interruptible, so this is the only point where it can take
            // effect, short of the wait itself in `untilCancelled` mode.
            if Task.isCancelled, !untilCancelled || passes > 0 { throw CancellationError() }
            passes += 1

            let attempt = if untilCancelled {
                try await modelLoad.runUnlessCancelled { [self] in await performLoad(generation: generation) }
            } else {
                await modelLoad.run { [self] in await performLoad(generation: generation) }
            }

            // Idle release supersedes this caller, unlike a variant change,
            // which still needs the retry below. A later load may retry normally.
            guard generation == modelGeneration else { return }
            if attempt.generation != generation {
                // This caller joined the launch download, or a load invalidated by an
                // earlier release. A job goes round again only if no other caller has
                // loaded the model meanwhile; `loadModel()` rebuilds in any case. A pipe
                // is always the requested model's, since a change of model drops it.
                if untilCancelled, pipeInstalled {
                    try Task.checkCancellation()
                    return
                }
                continue
            }

            // Nothing is loaded. Run again in two cases. Either the attempt built a
            // pipe that is now gone, which means the reconcile dropped it because the
            // variant moved on while it ran. Or it failed for a variant that is no
            // longer the one requested, in which case the current one has not been
            // tried yet.
            //
            // The variant comparison alone would not do, and that is the subtle part:
            // the variant can change away and back while this caller is suspended, so
            // a discarded attempt for A can come back to `attempt.variant == "A" ==
            // modelVariant` and read as a plain failure. `builtPipe` is what tells the
            // two apart.
            //
            // A failure for the variant still requested is deliberately not repeated,
            // whether this call ran it or joined it. Repeating it would double the
            // wait and the failed download for every caller that arrives during an
            // offline load.
            //
            // No iteration cap. Each pass is a whole load, so this cannot spin: it
            // only goes round again when the variant changed during that pass, which
            // takes a user action per iteration (nothing in the load path writes
            // `modelVariant`, and the settings observer tracks only `AppSettings`).
            // A cap of N would restore the reported symptom on the Nth change.
            guard attempt.needsAnotherAttempt(
                pipeInstalled: pipeInstalled,
                requestedVariant: modelVariant,
                requestedOrigin: modelOrigin,
            ) else {
                return
            }
        }
    }
}

/// What one load attempt did, as much as a caller needs to decide whether to run
/// another one.
///
/// `builtPipe` is the part the variant name cannot carry: an attempt that built a
/// pipe and had it dropped again by the mid-load reconcile is superseded, and it
/// has to be told apart from one that simply failed. Since the variant can change
/// away and back while a caller is suspended, comparing names alone reads the
/// first case as the second and leaves nothing loaded (issue #738).
struct LoadAttempt: Sendable {
    let variant: String
    /// Compared along with `variant`, since two origins can carry a variant of the
    /// same name.
    let origin: WhisperKitModelOrigin
    /// True when `adoptPipe` ran through, whether or not the reconcile then
    /// discarded what it installed.
    let builtPipe: Bool
    var generation = 0
    /// True for a launch download that fetched the files and loaded nothing.
    var downloadedOnly = false

    /// Whether the caller has to run another attempt after observing this one.
    ///
    /// A pure decision so it can be tested directly. The case that motivates the
    /// `builtPipe` flag needs the variant to change away and back inside the window
    /// between a flight ending and its caller resuming, which no test can place
    /// reliably, so the timing is not what is pinned here: the rule is.
    func needsAnotherAttempt(
        pipeInstalled: Bool,
        requestedVariant: String,
        requestedOrigin: WhisperKitModelOrigin,
    ) -> Bool {
        guard !pipeInstalled else { return false }
        return builtPipe || variant != requestedVariant || origin != requestedOrigin
    }
}
