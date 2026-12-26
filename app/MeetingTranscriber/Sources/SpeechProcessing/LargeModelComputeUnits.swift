import Core
import CoreML
import Foundation
import os.log

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "LargeModelComputeUnits")

/// Where to run WhisperKit's audio encoder.
///
/// macOS 27 on M1, M2 and M3 runs a Core ML model with more than 1 GiB of
/// weights on the CPU when asked for `.cpuAndNeuralEngine`, without an error or
/// a log line. The encoder of the default WhisperKit model has 1.27 GB. On
/// those Macs such an encoder asks for the GPU instead, which is the
/// workaround WhisperKit recommends.
///
/// Sources: which chips and systems are affected, "over 1 GB" and the
/// workaround are from the release notes of WhisperKit 1.2.0 (Apple feedback
/// FB26029651). Confirmed here on one machine only, an M3 Max with macOS 27.3;
/// M1 and M2 were not measured. The numbers are in
/// docs/architecture/transcription.md.
///
/// This can go once Apple fixes it. No CI lane can tell, because the quality
/// job runs on virtual Macs: after a macOS update, run
/// `WhisperKitQualityTests.test_macOSStillSendsTheDefaultEncoderToTheCPU` by
/// hand on a physical M1 to M3. It asks Core ML where the encoder would run and
/// goes red on a system that has the fix.
enum LargeModelComputeUnits {
    /// 1 GiB, 1073.7 MB. Found on that M3 Max with one graph at several weight
    /// sizes: 1057 MB (decimal) ran on the Neural Engine, 1090 MB on the CPU.
    static let neuralEngineWeightLimit = 1 << 30

    struct Host {
        let macOSMajor: Int
        /// `machdep.cpu.brand_string`, "Apple M3 Max".
        let chip: String

        static let current = Self(
            macOSMajor: ProcessInfo.processInfo.operatingSystemVersion.majorVersion, chip: readChip(),
        )

        /// macOS 28 and later count as affected until measured otherwise. A
        /// virtual machine ("Apple M1 (Virtual)") does not: it has no Neural
        /// Engine to fall back from, and its GPU is a paravirtual one.
        var sendsLargeModelsToTheCPU: Bool {
            guard macOSMajor >= 27, !chip.contains("Virtual"),
                  let generation = chip.firstMatch(of: /^Apple M(\d+)/)?.1 else { return false }
            return (1 ... 3).contains(Int(generation) ?? 0)
        }

        private static func readChip() -> String {
            var size = 0
            guard sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0) == 0, size > 0 else { return "" }
            var buffer = [UInt8](repeating: 0, count: size)
            guard sysctlbyname("machdep.cpu.brand_string", &buffer, &size, nil, 0) == 0 else { return "" }
            return String(bytes: buffer.prefix { $0 != 0 }, encoding: .utf8) ?? ""
        }
    }

    static func resolve(weightBytes: Int, host: Host = .current) -> MLComputeUnits {
        weightBytes > neuralEngineWeightLimit && host.sendsLargeModelsToTheCPU ? .cpuAndGPU : .cpuAndNeuralEngine
    }

    /// The units for a compiled bundle, by the size of its weights file. A
    /// bundle without one counts as small.
    static func resolve(bundle: URL, host: Host = .current) -> MLComputeUnits {
        // Resolved, because a model folder picked from a Hugging Face cache holds links.
        let weights = bundle.appendingPathComponent("weights/weight.bin").resolvingSymlinksInPath()
        let bytes = (try? weights.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        let units = resolve(weightBytes: bytes, host: host)
        if units == .cpuAndGPU {
            // Once per load. The bundle's name is WhisperKit's, never the user's.
            logger.info(
                // swiftlint:disable:next public_file_or_error_text
                "\(bundle.lastPathComponent, privacy: .public) (\(bytes / 1_000_000) MB) runs on the GPU: macOS \(host.macOSMajor) on \(host.chip, privacy: .public) would run it on the CPU",
            )
        }
        return units
    }
}
