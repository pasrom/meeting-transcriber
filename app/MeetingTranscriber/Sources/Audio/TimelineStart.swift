import Foundation

/// Which of the two tracks the shared timeline of a recording begins with.
///
/// The mix, the transcript and the diarization of two tracks count from the
/// start of the app track and shift the microphone by the offset between the
/// two. Except when the microphone was first: then the app track got silence in
/// front (`MicDelayNormalisation`), so both begin where the microphone did.
enum TimelineStart {
    /// Chosen, as `RecordedTime.tolerance`: the offset is made from when the first
    /// buffers arrived, which is a little after they were recorded.
    private static let tolerance: TimeInterval = 1

    /// A track there is a file of.
    struct Track {
        /// The time of day at which it begins, as captured.
        let start: Date?
    }

    /// `offsetRefused` says that the offset between the tracks was impossible
    /// (`MicDelayCheck`): one of the two times is wrong and nothing says which, also
    /// when only one of the tracks could be read back. `offset`, microphone minus
    /// app, is how far apart the tracks were laid. When the two times disagree
    /// with it, one of the tracks is in the wrong place.
    static func decide(app: Track?, mic: Track?, offset: TimeInterval, appPadded: Bool, offsetRefused: Bool) -> Date? {
        guard !offsetRefused else { return nil }
        guard let app, let mic else { return (app ?? mic)?.start }
        // With one time missing nothing can confirm where the other track lies.
        guard let appStart = app.start, let micStart = mic.start,
              abs(micStart.timeIntervalSince(appStart) - offset) <= tolerance else { return nil }
        return appPadded ? micStart : appStart
    }
}
