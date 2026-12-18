import FluidAudio
import Foundation

/// The two Cohere Transcribe 2.0 checkpoints the app offers. Raw values are
/// stored in `UserDefaults` and shown on `/state`, so they must stay stable.
///
/// Nano ships with an INT8 encoder. The full model ships in FP16 only, since
/// INT8 weights destroy its output (FluidAudio's Cohere notes). Both come from
/// the corrected exports (`cohere_encoder_v3`, `cohere_decoder_cache_external_v4`),
/// which the 2.0 repositories download by default.
enum CohereModelVariant: String, CaseIterable, Codable {
    case nano
    case full

    var model: CohereAsrConfig.Model {
        switch self {
        case .nano: .transcribe2Nano
        case .full: .transcribe2
        }
    }

    var label: String {
        switch self {
        case .nano: "2.0 Nano (fast, small)"
        case .full: "2.0 (most accurate, large)"
        }
    }

    /// Download size, memory and speed, so a user can choose before a
    /// gigabyte download starts. Numbers from one measurement run on an
    /// Apple M3 Max with 128 GB, release build, long recordings; they are
    /// labelled as such because nothing was measured on an 8 GB Mac.
    var hint: String {
        switch self {
        case .nano:
            "About 0.56 GB download and 0.35 to 0.7 GB of memory in use. "
                + "About 55 times real time, roughly 4.5 times WhisperKit Large V3 Turbo, "
                + "with slightly fewer errors than it in our tests. "
                + "Measured on an M3 Max."

        case .full:
            "About 4.1 GB download and up to 4.3 GB of memory in use, most of it the mapped model file. "
                + "About 21 times real time, roughly twice WhisperKit Large V3 Turbo, "
                + "with clearly fewer errors than Nano or WhisperKit Large V3 Turbo in our tests. "
                + "Measured on an M3 Max; not yet checked on an 8 GB Mac."
        }
    }
}
