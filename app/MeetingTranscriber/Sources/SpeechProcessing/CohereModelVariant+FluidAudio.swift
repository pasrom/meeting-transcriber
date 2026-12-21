import Core
import FluidAudio

/// The FluidAudio checkpoint behind each variant, for `CohereEngine`. Apart
/// from `CohereModelVariant` itself so the variant `AppSettings` stores does
/// not need FluidAudio.
extension CohereModelVariant {
    var model: CohereAsrConfig.Model {
        switch self {
        case .nano: .transcribe2Nano
        case .full: .transcribe2
        }
    }
}
