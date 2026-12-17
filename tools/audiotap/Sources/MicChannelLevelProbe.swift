@preconcurrency import AVFoundation
import Foundation

/// Per-channel RMS of the raw mic tap buffer over the first seconds of an
/// engine session, for a session that takes the explicit channel-0 path
/// (issue #1090). Channel 0 alone cannot tell a quiet array element from a
/// quiet room; the other channels beside it can.
///
/// One per engine session, fed only from that session's tap block. The sums
/// are sized up front and only this probe holds them, so they are updated in
/// place and the render thread allocates nothing until the one report.
final class MicChannelLevelProbe {
    /// Seconds of audio the report covers.
    static let window: Double = 3
    /// What a channel of exact zeros reports, rather than minus infinity.
    static let floorDBFS: Double = -120

    private let targetFrames: Int
    private var sums: [Double]
    private var frames = 0
    /// Channels every buffer so far carried, so a channel no buffer had is
    /// left out of the report rather than shown at the floor.
    private var measuredChannels: Int

    init(channelCount: Int, sampleRate: Double, seconds: Double = window) {
        targetFrames = max(1, Int(sampleRate * seconds))
        sums = [Double](repeating: 0, count: channelCount)
        measuredChannels = channelCount
    }

    /// Accumulates `buffer`; returns each channel's level in dBFS exactly once,
    /// with the buffer that completes the window, and an empty array otherwise.
    func add(_ buffer: AVAudioPCMBuffer) -> [Double] {
        guard frames < targetFrames else { return [] }
        let count = Int(buffer.frameLength)
        measuredChannels = min(measuredChannels, Int(buffer.format.channelCount))
        // Interleaved buffers hold every channel in one stride of the first
        // pointer; deinterleaved ones have one pointer per channel, stride 1.
        let interleaved = buffer.format.isInterleaved
        let stride = buffer.stride
        if let data = buffer.floatChannelData {
            for channel in 0 ..< measuredChannels {
                let start = interleaved ? data[0] + channel : data[channel]
                sums[channel] += Self.sumOfSquares(start, count: count, stride: stride) { Double($0) }
            }
        } else if let data = buffer.int16ChannelData {
            for channel in 0 ..< measuredChannels {
                let start = interleaved ? data[0] + channel : data[channel]
                sums[channel] += Self.sumOfSquares(start, count: count, stride: stride) { Double($0) / 32768 }
            }
        }
        frames += count
        guard frames >= targetFrames else { return [] }
        // log10(0) is minus infinity, which the floor turns into -120.
        return sums.prefix(measuredChannels).map { sum in
            max(Self.floorDBFS, 20 * log10((sum / Double(frames)).squareRoot()))
        }
    }

    private static func sumOfSquares<Sample>(
        _ start: UnsafeMutablePointer<Sample>, count: Int, stride: Int, _ value: (Sample) -> Double,
    ) -> Double {
        var sum: Double = 0
        for frame in 0 ..< count {
            let sample = value(start[frame * stride])
            sum += sample * sample
        }
        return sum
    }
}

/// The unconditional line for a session that takes the explicit channel-0
/// path. No device UID or name: the line is unconditional and lands in the
/// redacted log file (see `diagnostics.md`), so it names only the transport.
/// `boost` says whether the session's track gets `MicRawArrayGain`.
func micChannelZeroLogLine(format: AVAudioFormat, device: MicInputDevice?, rawArray: Bool, boost: Bool) -> String {
    let layout = format.channelLayout.map { String(format: "0x%X", $0.layoutTag) } ?? "none"
    return "Mic channel 0 path: layout=\(layout) channels=\(format.channelCount) rate=\(Int(format.sampleRate))"
        + " transport=\(transportTypeName(device?.transportType)) rawArray=\(rawArray ? "yes" : "no")"
        + " boost=\(boost ? "yes" : "no")"
}

/// The one line `MicChannelLevelProbe`'s report becomes. Raw: the tap
/// buffer before the converter and any gain, so a boosted session still
/// shows how quiet its array elements are.
func micChannelLevelsLogLine(levels: [Double], inputVolume: Float?) -> String {
    let channels = levels.enumerated()
        .map { "ch\($0.offset)=\(String(format: "%.1f", $0.element))" }
        .joined(separator: " ")
    let volume = inputVolume.map { String(format: "%.2f", $0) } ?? "?"
    return "Mic raw channel levels after \(Int(MicChannelLevelProbe.window)) s: \(channels) dBFS inputVolume=\(volume)"
}
