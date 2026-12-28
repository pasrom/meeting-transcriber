#if DEBUG
    import FluidAudio
    import Foundation

    /// Test seams built from the engine's own ones, which sit next to the
    /// private state they replace.
    extension ParakeetEngine {
        /// Replaces the whole model load, so a test can park it without
        /// downloading or compiling a model.
        func installModelLoadForTesting(_ load: @escaping @MainActor () async -> Void) {
            installModelManagerForTesting {
                await load()
                return nil
            }
        }

        /// Installs the final ASR decode boundary for focused lifecycle tests. It
        /// is excluded from release builds; production always uses `AsrManager`.
        func installTranscriptionForTesting(
            file: @escaping (URL, Language?) async throws -> ASRResult,
            samples: @escaping ([Float]) async throws -> ASRResult,
        ) {
            installFileTranscriptionForTesting(file)
            installSampleTranscriptionForTesting(samples)
        }
    }
#endif
