@testable import Audio
@preconcurrency import AVFoundation
@testable import MeetingTranscriber
import XCTest

/// A movie with one audio track per tone, each a second of a sine wave.
func makeMultiTrackMovie(tones: [Double], in dir: URL) async throws -> URL {
    let rate = 16000
    let composition = AVMutableComposition()
    for tone in tones {
        let wav = dir.appendingPathComponent("\(Int(tone)).wav")
        let samples = (0 ..< rate).map { Float(0.5 * sin(2 * .pi * tone * Double($0) / Double(rate))) }
        try AudioMixer.saveWAV(samples: samples, sampleRate: rate, url: wav)
        let asset = AVURLAsset(url: wav)
        let sources = try await asset.loadTracks(withMediaType: .audio)
        let source = try XCTUnwrap(sources.first)
        let track = try XCTUnwrap(
            composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid),
        )
        try await track.insertTimeRange(source.load(.timeRange), of: source, at: .zero)
    }
    let movie = dir.appendingPathComponent("tracks.mov")
    let export = try XCTUnwrap(AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough))
    export.outputURL = movie
    export.outputFileType = .mov
    await export.export()
    if let error = export.error { throw error }
    return movie
}
