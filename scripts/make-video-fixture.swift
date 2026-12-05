#!/usr/bin/env swift
// Muxes an audio file under a generated picture into a QuickTime or MPEG-4
// movie, so an import lane can feed the app a real video container (an H.264
// video track beside an AAC audio track) without ffmpeg, which a stock macOS
// guest does not have.
//
// Two steps, each through AVFoundation alone: a still grey picture written
// with AVAssetWriter at one frame a second for the audio's length, then both
// tracks composed and exported (the export encodes the audio to AAC).
//
// Usage: make-video-fixture.swift --audio IN --out OUT.mov|OUT.mp4
// Exit: 0 written, 1 a step failed (reason on stderr), 2 usage.

import AVFoundation
import CoreVideo
import Foundation

func argument(_ name: String) -> String? {
    guard let i = CommandLine.arguments.firstIndex(of: name), i + 1 < CommandLine.arguments.count else { return nil }
    return CommandLine.arguments[i + 1]
}

func die(_ message: String) -> Never {
    FileHandle.standardError.write(Data("make-video-fixture: \(message)\n".utf8))
    exit(1)
}

guard let audioPath = argument("--audio"), let outPath = argument("--out") else {
    FileHandle.standardError.write(Data("usage: make-video-fixture.swift --audio IN --out OUT.mov|OUT.mp4\n".utf8))
    exit(2)
}
let outURL = URL(fileURLWithPath: outPath)
let fileType: AVFileType = outURL.pathExtension.lowercased() == "mp4" ? .mp4 : .mov
let audioAsset = AVURLAsset(url: URL(fileURLWithPath: audioPath))
let seconds = Int(CMTimeGetSeconds(audioAsset.duration).rounded(.up))
guard seconds > 0 else { die("no duration in \(audioPath)") }

// Step 1: the picture.
let videoURL = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("picture-\(getpid()).mov")
try? FileManager.default.removeItem(at: videoURL)
guard let writer = try? AVAssetWriter(outputURL: videoURL, fileType: .mov) else { die("no asset writer") }
let side = 64
let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
    AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: side, AVVideoHeightKey: side,
])
let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
    kCVPixelBufferWidthKey as String: side, kCVPixelBufferHeightKey as String: side,
])
writer.add(input)
guard writer.startWriting() else { die("startWriting: \(writer.error?.localizedDescription ?? "?")") }
writer.startSession(atSourceTime: .zero)
var buffer: CVPixelBuffer?
CVPixelBufferCreate(nil, side, side, kCVPixelFormatType_32BGRA, nil, &buffer)
guard let frame = buffer else { die("no pixel buffer") }
CVPixelBufferLockBaseAddress(frame, [])
memset(CVPixelBufferGetBaseAddress(frame), 0x80, CVPixelBufferGetDataSize(frame))
CVPixelBufferUnlockBaseAddress(frame, [])
for second in 0 ... seconds {
    while !input.isReadyForMoreMediaData { usleep(1000) }
    guard adaptor.append(frame, withPresentationTime: CMTime(value: CMTimeValue(second), timescale: 1)) else {
        die("append frame \(second): \(writer.error?.localizedDescription ?? "?")")
    }
}
input.markAsFinished()
let written = DispatchSemaphore(value: 0)
writer.finishWriting { written.signal() }
written.wait()
guard writer.status == .completed else { die("finishWriting: \(writer.error?.localizedDescription ?? "?")") }

// Step 2: both tracks into one movie.
let composition = AVMutableComposition()
let range = CMTimeRange(start: .zero, duration: audioAsset.duration)
let videoAsset = AVURLAsset(url: videoURL)
guard let sourceVideo = videoAsset.tracks(withMediaType: .video).first,
      let sourceAudio = audioAsset.tracks(withMediaType: .audio).first,
      let videoTrack = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
      let audioTrack = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
else { die("could not read the source tracks") }
do {
    try videoTrack.insertTimeRange(range, of: sourceVideo, at: .zero)
    try audioTrack.insertTimeRange(range, of: sourceAudio, at: .zero)
} catch {
    die("compose: \(error.localizedDescription)")
}
guard let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality) else {
    die("no export session")
}
try? FileManager.default.removeItem(at: outURL)
export.outputURL = outURL
export.outputFileType = fileType
let exported = DispatchSemaphore(value: 0)
export.exportAsynchronously { exported.signal() }
exported.wait()
try? FileManager.default.removeItem(at: videoURL)
guard export.status == .completed else { die("export: \(export.error?.localizedDescription ?? "status \(export.status.rawValue)")") }
print("wrote \(outPath)")
