import Foundation

/// What the app channel's level poll reads. Split out of
/// `AppAudioCapture.swift` to keep it under the 600-line lint cap.
@available(macOS 14.2, *)
public extension AppAudioCapture {
    internal var carriesOnlyNoiseFloor: Bool {
        noiseFloorSensor.withLock { $0.isFloorOnly }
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
