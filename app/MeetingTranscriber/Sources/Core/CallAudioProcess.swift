/// Which process carries the call audio of an app that does not carry it
/// itself (issue #1148).
///
/// Phone and FaceTime are front ends: the system daemon `avconferenced` opens
/// the microphone and the voice processing for their calls. It belongs to
/// neither app's bundle, and macOS does not hold either app responsible for
/// it, so neither the bundle walk nor `ProcessResponsibility` finds it. A tap
/// on the app alone got no buffer for a whole phone call.
///
/// The one place that knows this. Tap resolution reads it to add the daemon to
/// a recording started by hand and to standalone live captions, detection to
/// recognise a FaceTime call by its microphone owner. A detected call does not
/// go through the lookup: the process it was detected by is the daemon, and
/// the recorder taps that pid alone.
///
/// What is measured: during a FaceTime audio call the daemon owns the
/// microphone and the app never does (macOS 26.5.2). During a phone call the
/// daemon owns the microphone and renders the far end, and the Phone process
/// runs neither input nor output (macOS 27.3). That it also renders the far
/// end of a FaceTime call follows from that and has not been measured.
///
/// The daemon serves AV conferencing in general and nothing says for which app
/// it is working, so only these two apps have an entry: any other recording
/// stays clear of it. A FaceTime recording does take in a phone call that runs
/// at the same time, and the other way round.
package enum CallAudioProcess {
    static let faceTimeBundleID = "com.apple.FaceTime"
    static let phoneBundleID = "com.apple.mobilephone"
    static let conferenceDaemonBundleID = "com.apple.avconferenced"

    private static let byApp: [String: [String]] = [
        faceTimeBundleID: [conferenceDaemonBundleID],
        phoneBundleID: [conferenceDaemonBundleID],
    ]

    /// The bundle IDs of the processes that carry the call audio of the app
    /// with `appBundleID`, besides the app's own. Empty for every other app.
    package static func bundleIDs(forApp appBundleID: String?) -> [String] {
        appBundleID.flatMap { byApp[$0] } ?? []
    }

    /// What to call the apps whose calls the process with `bundleID` carries,
    /// in a message; nil for a process without an entry.
    package static func appNames(carriedBy bundleID: String?) -> String? {
        bundleID == conferenceDaemonBundleID ? "Phone or FaceTime" : nil
    }

    /// The bundle IDs a FaceTime call can be recognised by. The app's own is
    /// kept in case another macOS version attributes the microphone to it.
    package static let faceTimeMicOwners = [faceTimeBundleID] + bundleIDs(forApp: faceTimeBundleID)
}
