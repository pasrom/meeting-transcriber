import Audio
import AudioTapLib
import Core
import Foundation
import os.log

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "PipelineQueue+DigitalSilence")

/// Warns when the app-audio track, or a recording's only track, holds nothing
/// but zeros. No later stage reports it: the engine returns no text and the
/// diarizer no speakers, as for a track on which nobody spoke.
///
/// Read from the file, not the live signal. Recordings are 16-bit, so whatever
/// stayed below about -96 dBFS is 0 there too. That is why the microphone of a
/// two-track recording is left out: a headset with a noise gate or its mute
/// button on can record exactly that from someone who only listens. While the app
/// carries audio, a dead microphone is reported during the recording
/// (`ChannelFaultMonitor`).
extension PipelineQueue {
    static let singleTrackSilenceWarning = "This recording holds only digital silence."

    /// Conditional, because the app may have played nothing.
    static var appTrackSilenceWarning: String {
        "The app-audio track holds only digital silence. If the other participants spoke, check that "
            + "Meeting Transcriber is enabled under \(SystemSettingsPaths.screenRecording), and whether a "
            + "third-party audio tool (SoundSource, Audio Hijack, Loopback, Krisp) is intercepting the "
            + "meeting app's audio."
    }

    func warnAboutDigitalSilence(in url: URL?, _ warning: String, jobID: UUID) async {
        // Off the main actor: a track of zeros is read to its end.
        guard let url, await Task.detached(operation: { AudioMixer.isDigitalSilence(at: url) }).value else { return }
        logger.warning("[\(PipelineJob.shortID(for: jobID), privacy: .public)] digital_silence")
        addWarning(id: jobID, warning)
    }
}
