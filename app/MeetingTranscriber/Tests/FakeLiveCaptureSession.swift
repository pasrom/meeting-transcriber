@testable import Audio
import AudioTapLib
import Foundation
@testable import MeetingTranscriber

/// A capture for standalone caption tests: it opens nothing, can be told to
/// fail its start, and counts its stops.
final class FakeLiveCaptureSession: AudioCapturing {
    struct StartFailed: LocalizedError {
        var errorDescription: String? {
            "no tap"
        }
    }

    var startError: (any Error)?
    private(set) var stops = 0
    var onStop: (() -> Void)?
    var appLevelDBFS: Double = -120
    var micLevelDBFS: Double = -120
    var appCaptureGaveUp = false
    var appCaptureStartFailure: AppStartFailure?
    var micCaptureGaveUp = false
    var micCaptureStartTimedOut = false
    var appSilentTrackWatchdogGaveUp = false
    var micDeliveryUnrecovered = false
    var appWriteFailure: TrackWriteFailure?
    var micWriteFailure: TrackWriteFailure?
    var appCarriesOnlyNoiseFloor = false
    var appUntappedCalls: [UntappedCall] = []
    var micEnteredRawArrayState = false
    var micOnRawArray = false
    var micRawArrayBoosted = false
    var micCaptureStall = MicCaptureStall()
    var appSignalAges: ChannelSignalAges = .unknown
    var micSignalAges: ChannelSignalAges = .unknown
    var measuredMicDelay: TimeInterval?
    var hasOpenMic = true
    var captureEvents: CaptureEventLogSnapshot = .empty

    func setMicMuted(_: Bool) -> MicMuteTimeline? {
        nil
    }

    func start() throws {
        if let startError { throw startError }
    }

    func stop() -> AudioCaptureResult {
        stops += 1
        onStop?()
        return AudioCaptureResult(
            appAudioFileURL: nil, micAudioFileURL: nil, actualSampleRate: 16000, actualChannels: 1, micDelay: 0,
        )
    }
}
