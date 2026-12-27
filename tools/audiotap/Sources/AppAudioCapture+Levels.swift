import Foundation

/// What the app channel has delivered, as the level poll and the session read it. Split out of
/// `AppAudioCapture.swift` to keep it under the 600-line lint cap.
@available(macOS 14.2, *)
public extension AppAudioCapture {
    /// mach_absolute_time() of the recording's first audio callback, 0 before it.
    var appFirstFrameTime: UInt64 {
        firstFrameTicks.withLock { $0 }
    }

    internal var carriesOnlyNoiseFloor: Bool {
        noiseFloorSensor.withLock { $0.isFloorOnly }
    }

    /// Whether the input may be opened next to this capture, which the
    /// microphone's recovery waits for (issue #1092): the tap installed now
    /// has delivered, so its device has run a cycle (issue #693). A tap that
    /// was replaced says nothing about the one in place, and between two taps
    /// the answer is no. Once the app track was given up there is no tap left
    /// to disturb, and holding the microphone back would lose that track too.
    /// Main queue.
    internal var allowsOpeningTheInput: Bool {
        tapSession?.hasDelivered ?? restartArbiter.withLock { $0.phase == .gaveUp }
    }

    /// Returns the instantaneous app-audio level in dBFS, decayed to -120 if
    /// no buffer arrived in the last 0.5 seconds (e.g. tap died, device
    /// unplugged): without that, a stale reading would look like live audio.
    var currentLevelDBFS: Double {
        levelPublisher.currentLevelDBFS
    }

    /// See `ChannelSignalAges`: the level alone folds "no buffers", "buffers of
    /// zeroes" and "a real but very quiet buffer" into one number.
    var currentSignalAges: ChannelSignalAges {
        levelPublisher.currentSignalAges
    }
}
