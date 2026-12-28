import AudioTapLib

/// The two live sinks of one capture feeding the captions: a recording's, or
/// standalone captions'.
struct LiveCaptionSinks {
    let mic: LiveAudioSink
    let app: LiveAudioSink
    let transcript: OpenedTranscript
}

/// The transcript file one capture's reset opened. Empty until that reset ran, which can be
/// after the sinks were handed out, and without a file to write.
@MainActor
final class OpenedTranscript {
    var file: LiveTranscriptFile?
}

/// Recording audio sinks forwarding each channel to its caption and language-probe feeds.
extension LiveTranscriptionController {
    /// Drops capture before every feed, discards buffered/held audio and blocks
    /// in-flight pre-pause decodes so no caption model output publishes while paused.
    func setPaused(_ paused: Bool) {
        guard paused != isPaused else { return }
        isPaused = paused
        for feed in [micFeed, appFeed, micProbeFeed, appProbeFeed] {
            feed.setPaused(paused)
        }
        if paused {
            captions.setDetectingLanguage(false)
            captions.clearHypotheses()
        } else if runtimeState == .detecting || runtimeState == .preparing {
            // Unpauses after `prepareForNextRecording()` armed its probe (for a recording or standalone captions).
            captions.setDetectingLanguage(true)
        }
    }

    /// Mic-channel live sink. Hand this to `DualSourceRecorder.micLiveSink`
    /// before `recorder.start(...)`. Buffers arrive on the microphone input's
    /// thread; the closure yields into the channel's bounded feed and returns
    /// immediately — no task spawn, no actor hop on the audio thread.
    var micSink: LiveAudioSink {
        let sink = micFeed.sink
        let probe = micProbeFeed.sink
        return { buffer in
            sink(buffer)
            probe(buffer)
        }
    }

    /// App-channel live sink. Hand this to `DualSourceRecorder.appLiveSink`
    /// before `recorder.start(...)`. Buffers arrive on the CATap IOProc
    /// thread, normally already capture-time resampled to 16 kHz mono (raw
    /// device rate only on the resampler-nil fallback) — the feed's consumer
    /// runs them through `LiveAudioResampler`, which passes 16 kHz mono
    /// through unchanged.
    var appSink: LiveAudioSink {
        let sink = appFeed.sink
        let probe = appProbeFeed.sink
        let reference = echoReference
        return { buffer in
            reference.append(buffer)
            sink(buffer)
            probe(buffer)
        }
    }
}
