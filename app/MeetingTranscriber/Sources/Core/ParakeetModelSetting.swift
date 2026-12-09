import Foundation

/// Which Parakeet TDT checkpoint the Parakeet engine loads.
///
/// Both are FluidAudio Core ML builds of the same architecture (0.6B TDT, 25
/// languages, same tokenizer, window and decoder contract), so every decode
/// path, the language hint and vocabulary boosting apply unchanged; only the
/// weights differ. Ultra is moondream's post-training of v3
/// (`FluidInference/parakeet-ultra-coreml`, CC-BY-4.0 like v3, about 630 MB,
/// macOS 14 like v3). FluidAudio's benchmarks put its WER below v3's in the 24
/// FLEURS languages they cover, at about the same speed. v3 stays the default so
/// nothing changes, and nothing is downloaded, for anyone who does not pick Ultra.
///
/// Kept free of FluidAudio types, like `parakeetLanguage`: `ParakeetEngine`
/// maps it to `AsrModelVersion`, so the settings layer does not import
/// FluidAudio.
package enum ParakeetModelSetting: String, CaseIterable, Codable {
    case v3
    case ultra

    package var label: String {
        switch self {
        case .v3: "Parakeet TDT v3"
        case .ultra: "Parakeet Ultra"
        }
    }
}
