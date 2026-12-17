@testable import AudioTapLib
@preconcurrency import AVFoundation

/// A microphone engine session that reports a fixed hardware format and keeps
/// the tap block the handler installs, so a test can drive real buffers through
/// the production tap block and read back what reached the file.
final class MicTapSession: MicEngineSessionProviding {
    let followsSystemDefaultInput = false
    let notificationObject: AnyObject = NSObject()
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
