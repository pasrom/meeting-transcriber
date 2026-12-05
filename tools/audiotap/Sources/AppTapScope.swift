/// Which processes the app tap hears.
public enum AppTapScope: Sendable, Equatable {
    /// The configured PIDs: a meeting app and its helper tree.
    case processes
    /// Every process on the system except this one, so captions never hear
    /// the app's own sounds.
    case systemWide
}
