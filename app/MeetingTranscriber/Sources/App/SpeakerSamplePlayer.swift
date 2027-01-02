import AVFoundation
import Observation

/// Plays the voice samples of the naming window, one at a time. Loading one
/// takes a moment and can take longer than loading the next, so only the sample
/// asked for last may start: a voice heard under another one's button would be
/// named, or left out of the transcript, for somebody else.
@Observable
@MainActor
final class SpeakerSamplePlayer {
    /// A sample that can be played, and how long it is.
    struct Sample {
        let duration: TimeInterval
        let play: () -> Void
        let stop: () -> Void
    }

    /// The speaker whose button stops the sample.
    private(set) var playingLabel: String?
    @ObservationIgnored private var sample: Sample?
    /// Loads and plays the sample asked for last; cancelled by the next one.
    @ObservationIgnored private var playback: Task<Void, Never>?
    private let makeSample: @MainActor (Data) -> Sample?

    init(makeSample: @escaping @MainActor (Data) -> Sample? = SpeakerSamplePlayer.audioSample) {
        self.makeSample = makeSample
    }

    /// Plays what `load` returns, in place of anything still loading or playing.
    /// `load` reads files, so it runs off the main thread.
    func play(_ label: String, load: @escaping @Sendable () -> Data?) {
        stop()
        playback = Task { [weak self] in
            // Replaced before its turn came: the read would be for nothing.
            guard !Task.isCancelled else { return }
            let data = await Task.detached { load() }.value
            guard !Task.isCancelled, let self, let data, let sample = makeSample(data) else { return }
            self.sample = sample
            sample.play()
            playingLabel = label
            // Reset the button when it is over.
            try? await Task.sleep(for: .seconds(sample.duration + 0.1))
            guard !Task.isCancelled else { return }
            playingLabel = nil
        }
    }

    func stop() {
        playback?.cancel()
        playback = nil
        sample?.stop()
        sample = nil
        playingLabel = nil
    }

    private static func audioSample(_ data: Data) -> Sample? {
        guard let player = try? AVAudioPlayer(data: data) else { return nil }
        return Sample(duration: player.duration, play: { player.play() }, stop: { player.stop() })
    }
}
