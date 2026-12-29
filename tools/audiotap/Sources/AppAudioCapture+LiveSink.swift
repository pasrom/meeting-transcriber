import CoreAudio
import Foundation

/// Live-buffer forwarding for `AppAudioCapture`. Extracted to a sibling file so
/// `AppAudioCapture.swift` stays under the 600-line lint cap; same pattern as
/// `AppAudioCapture+PIDTranslation.swift`.
@available(macOS 14.2, *)
extension AppAudioCapture {
    /// Not once the stop went on without the writer: what it still has goes into
    /// the file alone, since the captions can belong to the next recording by then.
    /// Under the lock, so that the stop does not return in the middle of it; a
    /// sink only queues the buffer.
    private func handToLiveSink(_ buffer: LiveAudioBuffer) {
        guard let liveSink else { return }
        stoppedWithoutWriter.withLock { stopped in
            if !stopped { liveSink(buffer) }
        }
    }

    /// Hand already-resampled 16 kHz mono samples to the optional live sink —
    /// the same data `writeCapturedBuffer` writes to the file fd. The normal
    /// path: forwarding the resampled buffer means the app side doesn't resample
    /// a second time (`LiveAudioResampler` short-circuits 16 kHz mono). Gap-fill
    /// silence is deliberately excluded; only the buffer's real samples flow
    /// here. Short-circuits when no sink is installed.
    ///
    /// Stamped with the time the callback began, not the time of the call: a
    /// buffer can have waited in the ring, and the echo reference places the
    /// app's sound against the microphone's by this stamp.
    func forwardToLiveSink(monoSamples: [Float], arrivedAt ticks: UInt64) {
        guard liveSink != nil, !monoSamples.isEmpty else { return }
        handToLiveSink(LiveAudioBuffer(
            samples: monoSamples,
            channelCount: 1,
            sampleRate: Int(speechSampleRate),
            hostTime: ticks,
        ))
    }

    /// Copy the interleaved float32 IOProc buffer into `[Float]` and hand it
    /// to the optional live sink at the raw device rate/channels. Fallback only:
    /// used when no resampler was built (`writeCapturedBuffer`'s `resampler ==
    /// nil` branch), so the live path still gets audio it can resample itself.
    /// Short-circuits when no sink is installed so the batch-only path stays
    /// allocation-free.
    func forwardToLiveSink(data: UnsafeMutableRawPointer, byteCount: Int, arrivedAt ticks: UInt64) {
        guard liveSink != nil else { return }
        let sampleCount = byteCount / MemoryLayout<Float>.size
        guard sampleCount > 0 else { return }
        let buf = UnsafeBufferPointer(
            start: data.assumingMemoryBound(to: Float.self), count: sampleCount,
        )
        let samples = Array(buf)
        let channelCount = max(actualChannels, 1)
        let rate = actualSampleRate > 0 ? actualSampleRate : sampleRate
        handToLiveSink(LiveAudioBuffer(
            samples: samples,
            channelCount: channelCount,
            sampleRate: rate,
            hostTime: ticks,
        ))
    }
}
