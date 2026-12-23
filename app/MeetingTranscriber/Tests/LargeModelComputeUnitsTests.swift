import CoreML
@testable import MeetingTranscriber
@testable import SpeechProcessing
import WhisperKit
import XCTest

/// macOS 27 on M1 to M3 runs a Core ML model with more than 1 GiB of weights
/// on the CPU when it is asked for the Neural Engine. Which bundle, chip and
/// system that concerns, and that the WhisperKit pipe is told so.
final class LargeModelComputeUnitsTests: XCTestCase {
    private typealias Host = LargeModelComputeUnits.Host

    private let limit = LargeModelComputeUnits.neuralEngineWeightLimit
    private let affected = Host(macOSMajor: 27, chip: "Apple M3 Max")

    func testAModelOverTheLimitLeavesTheNeuralEngineOnAnAffectedMac() {
        XCTAssertEqual(LargeModelComputeUnits.resolve(weightBytes: limit + 1, host: affected), .cpuAndGPU)
    }

    /// The medium encoder, the compressed variants.
    func testAModelUpToTheLimitStaysOnTheNeuralEngine() {
        XCTAssertEqual(LargeModelComputeUnits.resolve(weightBytes: limit, host: affected), .cpuAndNeuralEngine)
    }

    func testOnlyM1ToM3OnMacOS27AndLaterAreAffected() {
        let hosts: [(Host, Bool)] = [
            (Host(macOSMajor: 27, chip: "Apple M1"), true),
            (Host(macOSMajor: 27, chip: "Apple M2 Pro"), true),
            (Host(macOSMajor: 28, chip: "Apple M3 Ultra"), true),
            (Host(macOSMajor: 26, chip: "Apple M3 Max"), false),
            (Host(macOSMajor: 27, chip: "Apple M4"), false),
            (Host(macOSMajor: 27, chip: "Apple M10"), false),
            (Host(macOSMajor: 27, chip: "Apple M1 (Virtual)"), false),
            (Host(macOSMajor: 27, chip: "Apple processor"), false),
            (Host(macOSMajor: 27, chip: ""), false),
        ]
        for (host, isAffected) in hosts {
            XCTAssertEqual(
                LargeModelComputeUnits.resolve(weightBytes: limit + 1, host: host),
                isAffected ? .cpuAndGPU : .cpuAndNeuralEngine, "\(host)",
            )
        }
    }

    /// The wiring: the encoder goes by the size of its weights. The decoder
    /// stays where WhisperKit puts it, also when it is over the limit itself.
    /// The mel model keeps its own setting either way: both are arguments of one
    /// `ModelComputeOptions`, so each case checks both.
    func testThePipeConfigMovesALargeEncoderOnly() throws {
        let folder = try makeTempDirectory(prefix: "wk-units")
        for bundle in ["AudioEncoder", "TextDecoder"] {
            try writeWeights(limit + 1, bundle: bundle, in: folder)
        }

        let large = try XCTUnwrap(
            WhisperKitModelSource.pipeConfig(variant: "large", folder: folder, host: affected).computeOptions,
        )
        XCTAssertEqual(large.audioEncoderCompute, .cpuAndGPU)
        XCTAssertEqual(large.melCompute, .cpuAndGPU)
        XCTAssertEqual(large.textDecoderCompute, ModelComputeOptions().textDecoderCompute)

        try writeWeights(limit, bundle: "AudioEncoder", in: folder)
        let small = try XCTUnwrap(
            WhisperKitModelSource.pipeConfig(variant: "large", folder: folder, host: affected).computeOptions,
        )
        XCTAssertEqual(small.audioEncoderCompute, .cpuAndNeuralEngine)
        XCTAssertEqual(small.melCompute, .cpuAndGPU)
    }

    /// The Hugging Face cache stores weights once and links to them.
    func testLinkedWeightsCountWithTheirOwnSize() throws {
        let folder = try makeTempDirectory(prefix: "wk-units")
        try writeWeights(limit + 1, bundle: "Stored", in: folder)
        let linked = folder.appendingPathComponent("AudioEncoder.mlmodelc/weights", isDirectory: true)
        try FileManager.default.createDirectory(at: linked, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: linked.appendingPathComponent("weight.bin"),
            withDestinationURL: folder.appendingPathComponent("Stored.mlmodelc/weights/weight.bin"),
        )

        XCTAssertEqual(
            LargeModelComputeUnits.resolve(bundle: folder.appendingPathComponent("AudioEncoder.mlmodelc"), host: affected),
            .cpuAndGPU,
        )
    }

    /// Everywhere else the pipe asks for what WhisperKit would pick itself, bar
    /// the mel model, whose units are the same on every Mac.
    func testAnUnaffectedMacKeepsWhisperKitsOwnUnitsForEncoderAndDecoder() throws {
        let folder = try makeTempDirectory(prefix: "wk-units")
        for bundle in ["AudioEncoder", "TextDecoder"] {
            try writeWeights(limit + 1, bundle: bundle, in: folder)
        }
        let options = try XCTUnwrap(
            WhisperKitModelSource.pipeConfig(variant: "large", folder: folder, host: Host(macOSMajor: 27, chip: "Apple M4"))
                .computeOptions,
        )

        let library = ModelComputeOptions()
        XCTAssertEqual(options.audioEncoderCompute, library.audioEncoderCompute)
        XCTAssertEqual(options.textDecoderCompute, library.textDecoderCompute)
        XCTAssertEqual(options.melCompute, .cpuAndGPU)
    }

    func testTheCurrentHostIsRead() {
        XCTAssertGreaterThanOrEqual(Host.current.macOSMajor, 14)
        XCTAssertTrue(Host.current.chip.hasPrefix("Apple"), Host.current.chip)
    }

    /// Sparse, so a file over 1 GiB takes no room on the disk.
    private func writeWeights(_ bytes: Int, bundle: String, in folder: URL) throws {
        let weights = folder.appendingPathComponent("\(bundle).mlmodelc/weights", isDirectory: true)
        try FileManager.default.createDirectory(at: weights, withIntermediateDirectories: true)
        let file = weights.appendingPathComponent("weight.bin")
        FileManager.default.createFile(atPath: file.path, contents: nil)
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: UInt64(bytes))
        try handle.close()
    }
}
