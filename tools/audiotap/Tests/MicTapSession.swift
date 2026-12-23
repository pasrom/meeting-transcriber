@testable import AudioTapLib
@preconcurrency import AVFoundation

/// A microphone engine session that reports a fixed hardware format and keeps
/// the tap block the handler installs, so a test can drive real buffers through
/// the production tap block and read back what reached the file.
final class MicTapSession: MicEngineSessionProviding {
    let followsSystemDefaultInput = false
    var onConfigurationChange: (@Sendable () -> Void)?
    let format: AVAudioFormat
    var tapBlock: AVAudioNodeTapBlock?
    /// What `boundInputDevice` reports; nil by default, as a session that
    /// cannot identify its device reports.
    var reportedInputDevice: MicInputDevice?
    private(set) var boundInputDeviceReads = 0

    var boundInputDevice: MicInputDevice? {
        boundInputDeviceReads += 1
        return reportedInputDevice
    }

    init(format: AVAudioFormat) {
        self.format = format
    }

    // swiftlint:disable:next unneeded_throws_rethrows
    func hardwareFormat(deviceUID _: String?) throws -> AVAudioFormat {
        format
    }

    func installTap(format _: AVAudioFormat, block: @escaping AVAudioNodeTapBlock) {
        tapBlock = block
    }

    func start() {}
    func teardown() {}

    /// `seconds` of audio through the installed tap block, in 100 ms buffers
    /// with a constant level per channel (cycled when `levels` is shorter).
    func deliver(levels: [Float], seconds: Double) throws {
        let frames = AVAudioFrameCount(format.sampleRate / 10)
        for _ in 0 ..< Int((seconds * 10).rounded()) {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else {
                throw MicTapSessionError.noBuffer
            }
            buffer.frameLength = frames
            for channel in 0 ..< Int(format.channelCount) {
                buffer.floatChannelData?[channel].update(repeating: levels[channel % levels.count], count: Int(frames))
            }
            tapBlock?(buffer, AVAudioTime(hostTime: mach_absolute_time()))
        }
    }
}

enum MicTapSessionError: Error {
    case noBuffer
}

/// What a live sink received, collected across the tap thread.
final class LiveSinkLog: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Float] = []

    var samples: [Float] {
        lock.withLock { stored }
    }

    func append(_ new: [Float]) {
        lock.withLock { stored += new }
    }
}

/// Channel 0 of a written track, as floats.
func readWrittenMono(_ url: URL) throws -> [Float] {
    let file = try AVAudioFile(forReading: url)
    guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))
    else { throw MicTapSessionError.noBuffer }
    try file.read(into: buffer)
    guard let channel = buffer.floatChannelData?[0] else { throw MicTapSessionError.noBuffer }
    return Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
}

/// The RMS of samples in dBFS, -120 for none or all zeros.
func rmsDBFS(_ samples: some Collection<Float>) -> Double {
    let sum = samples.reduce(0.0) { $0 + Double($1) * Double($1) }
    return sum > 0 ? 10 * log10(sum / Double(samples.count)) : -120
}

/// The RMS of what reached a written track, after its 16-bit rounding,
/// skipping the resampler's settling at the start.
func writtenTrackLevelDBFS(_ url: URL) throws -> Double {
    try rmsDBFS(readWrittenMono(url).dropFirst(1600))
}

/// Speech-like bursts for a session's `deliver`: 300 ms at `speech`, 200 ms at
/// `floor`, the timing of `RawArraySignal.speech`, so the raw-array gain sees
/// speech well clear of its noise estimate.
func deliverBursts(
    seconds: Double, speech: Float = 0.001, floor: Float = 0.000_01, through deliver: (Float, Double) throws -> Void,
) rethrows {
    for _ in 0 ..< Int(seconds * 2) {
        try deliver(speech, 0.3)
        try deliver(floor, 0.2)
    }
}
