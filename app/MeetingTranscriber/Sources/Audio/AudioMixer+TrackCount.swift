import AVFoundation
import Foundation

package extension AudioMixer {
    /// How many audio tracks a file holds, nil when neither AVFoundation nor
    /// ffmpeg can tell.
    ///
    /// Every tier of `loadAudioAsFloat32` and the streaming path of
    /// `resampleFile` read the first track only. They are not mixed, because the
    /// others are often another language or already a mix of the rest.
    static func audioTrackCount(
        of url: URL, ffmpegBinary: String? = FFmpegHelper.ffmpegPath,
    ) async -> Int? {
        if !FFmpegHelper.ffmpegOnlyExtensions.contains(url.pathExtension.lowercased()),
           let tracks = try? await AVURLAsset(url: url).loadTracks(withMediaType: .audio), !tracks.isEmpty {
            return tracks.count
        }
        return await FFmpegHelper.audioTrackCount(url: url, binary: ffmpegBinary)
    }
}
