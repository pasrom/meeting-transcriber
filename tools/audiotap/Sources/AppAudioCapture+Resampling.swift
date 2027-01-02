@preconcurrency import AVFoundation
import CoreAudio
import Foundation
import os

private let logger = Logger(subsystem: "com.meetingtranscriber.audiotap", category: "AppAudioCapture")

/// When the device recorded a buffer and when its callback began, in mach ticks.
struct AppBufferTimes {
    let stamped: UInt64
    let arrived: UInt64
}

/// Capture-time resampling for `AppAudioCapture`. Folds each CATap buffer to
/// 16 kHz mono before the file write (issue #379 follow-up) so a mid-recording
/// output-device rate change can't time-warp the track the way a single
/// post-hoc resample did. Extracted to a sibling file so `AppAudioCapture.swift`
/// stays under the 600-line lint cap — same pattern as
/// `AppAudioCapture+LiveSink.swift`.
@available(macOS 14.2, *)
public extension AppAudioCapture {
    /// Format of the data actually written to the output fd: 16 kHz mono when
    /// the resampler is active (the normal case), else the raw device input
    /// (`actualSampleRate`/`actualChannels`) as a fallback. Read by
    /// `AudioCaptureSession` to describe the produced file.
    var outputSampleRate: Int {
        resampler != nil ? Int(speechSampleRate) : actualSampleRate
    }

    var outputChannels: Int {
        resampler != nil ? 1 : actualChannels
    }

    /// Resample + downmix one interleaved CATap buffer to 16 kHz mono and write
    /// it to `fd`, also forwarding the resampled buffer to the live sink. The
    /// converter is rebuilt on a mid-recording rate change. The resampler buffers
    /// internally, so a buffer that yields no output yet (converter priming) is
    /// simply not written — its samples emerge on a later call, no data lost.
    /// Falls back to the raw native-rate write *and* raw-format live-sink forward
    /// only if no resampler was built (not expected for a 16 kHz target).
    /// `hostTicks` is the buffer's hardware presentation time, used to fill
    /// device-restart gaps with silence so the track stays aligned to wall-clock;
    /// `arrivedTicks` is when its callback began, for the live sink.
    /// Runs on `writeQueue`.
    internal func writeCapturedBuffer(
        fd: Int32?, data: UnsafeMutableRawPointer, byteCount: Int, hostTicks: UInt64,
        arrivedAt arrivedTicks: UInt64,
    ) {
        guard resampler != nil else {
            if let fd { writeToTrack(data, count: byteCount, fd: fd) }
            forwardToLiveSink(data: data, byteCount: byteCount, arrivedAt: arrivedTicks)
            return
        }
        let floatCount = byteCount / MemoryLayout<Float>.size
        let channels = max(actualChannels, 1)
        // A rate change is followed from the buffer that confirms it, not from
        // the next one, which is why this hands back the rate to use here.
        let inputRate = adoptDeliveredRate(frames: floatCount / channels, hostTicks: hostTicks)
        let interleaved = Array(UnsafeBufferPointer(
            start: data.assumingMemoryBound(to: Float.self), count: floatCount,
        ))
        resampleForwardAndWrite(
            fd: fd, interleaved: interleaved,
            inputRate: inputRate, inputChannels: channels,
            times: AppBufferTimes(stamped: hostTicks, arrived: arrivedTicks),
        )
    }

    /// Core of `writeCapturedBuffer`, parameterised on the input rate/channels so
    /// it's drivable without a live CATap. Resamples to 16 kHz mono, fills any
    /// device-restart gap with silence (file only — the live path doesn't need
    /// gap-fill), writes the resampled samples to `fd`, and forwards those same
    /// samples to the live sink. Caller guarantees `resampler != nil`.
    internal func resampleForwardAndWrite(
        fd: Int32?, interleaved: [Float], inputRate: Int, inputChannels: Int, times: AppBufferTimes,
    ) {
        guard let resampler else { return }
        let rateBefore = resampler.inputRate
        let mono16k = resampler.process(
            interleaved, inputRate: inputRate, inputChannels: inputChannels,
        )
        // Only a rebuild for a new rate, never per buffer; one lock, one append.
        if rateBefore != 0, resampler.inputRate != rateBefore {
            eventLog.record(.app, .resamplerRebuilt(rateBefore: Double(rateBefore), rateAfter: Double(resampler.inputRate)))
        }
        guard !mono16k.isEmpty else { return }
        fillTimelineGap(fd: fd, times: times, outputFrames: mono16k.count)
        if let fd { writeFloats(mono16k, to: fd) }
        forwardToLiveSink(monoSamples: mono16k, arrivedAt: times.arrived)
    }

    /// Leave silence for a restart gap or a pause of the tap before this
    /// buffer's audio, so the app track stays aligned to wall-clock (issue #379
    /// follow-up). Skipped, not written: a pause can last an hour. Otherwise
    /// `MicCaptureHandler.fillTimelineGap`; the `TimelineAnchor` self-anchors on
    /// the first buffer and is never reset, so only a real gap produces silence.
    private func fillTimelineGap(fd: Int32?, times: AppBufferTimes, outputFrames: Int) {
        guard let fd else { return }
        let silence = timelineAnchor.silenceFramesBefore(
            hostSeconds: machTicksToSeconds(times.stamped), frameCount: outputFrames,
            arrivedAt: machTicksToSeconds(times.arrived),
        )
        trackWriter.noteFileStart(timelineAnchor.anchorHostSeconds)
        guard silence > 0 else { return }
        ioTiming.noteGap(seconds: Double(silence) / speechSampleRate)
        trackWriter.skip(bytes: silence * MemoryLayout<Float>.size, in: fd)
        if let line = Self.longPauseLine(silentFrames: silence) { logger.info("\(line, privacy: .public)") }
    }

    /// The log line for a gap of 10 s or more, nil for a shorter one: most
    /// restarts take about a second and have lines of their own. At most one line every
    /// 10 s that way.
    internal static func longPauseLine(silentFrames frames: Int) -> String? {
        let seconds = Double(frames) / speechSampleRate
        guard seconds >= 10 else { return nil }
        return "App audio: nothing arrived for \(String(format: "%.1f", seconds)) s, kept as silence so that the track stays aligned"
    }

    /// Hand bytes in the format of the written file to the track writer.
    private func writeToTrack(_ data: UnsafeRawPointer, count: Int, fd: Int32) {
        let bytesPerSecond = outputSampleRate * max(outputChannels, 1) * MemoryLayout<Float>.size
        trackWriter.write(data, count: count, bytesPerSecond: bytesPerSecond, to: fd)
    }

    /// Write a float buffer's raw bytes to `fd` through the track writer.
    private func writeFloats(_ samples: [Float], to fd: Int32) {
        samples.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                writeToTrack(base, count: raw.count, fd: fd)
            }
        }
    }
}
