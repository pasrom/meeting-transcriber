import Foundation

/// Whether a recording on this Mac, or the test recording, has heard an app
/// while Screen Recording was off, which proves that Audio Recording was
/// allowed: a tap without either permission delivers nothing but zeros
/// (issue #524). macOS has no public way
/// to ask for that permission, so this is all the app can know about it.
///
/// It says what was, not what is. Nothing takes it back when the permission is
/// withdrawn: zeros are no proof of that, an app that plays nothing can deliver
/// them too, and a wrong withdrawal would refuse someone whose setup works.
///
/// Kept in the preferences, so it goes by bundle identifier as the permission does.
package struct AppAudioHeardStore {
    package static let defaultsKey = "appAudioHeardWithoutScreenRecording"
    let defaults: UserDefaults

    package var wasHeard: Bool {
        defaults.bool(forKey: Self.defaultsKey)
    }

    package func note() {
        defaults.set(true, forKey: Self.defaultsKey)
    }
}
