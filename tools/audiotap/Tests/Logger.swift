@testable import AudioTapLib

/// The test target imports `os` next to AudioTapLib, so `Logger` would
/// otherwise resolve to `os.Logger` or be ambiguous.
typealias Logger = AudioTapLib.Logger
