import Foundation

/// Which session the microphone is recorded through.
enum MicInputSource {
    #if E2E_FAULT_INJECTION
        /// `engine` records through `AVAudioEngine` as before, so both inputs
        /// can be compared on the same hardware with the same app. Compiled out
        /// of every shipped build; it goes, together with `MicEngineSession`'s
        /// place in the recorder, once that comparison is done.
        static let overrideKey = "MEETINGTRANSCRIBER_MIC_INPUT"
    #endif

    static func makeSession() -> any MicEngineSessionProviding {
        #if E2E_FAULT_INJECTION
            if ProcessInfo.processInfo.environment[overrideKey] == "engine" {
                return MicEngineSession()
            }
        #endif
        return MicInputSession()
    }
}
