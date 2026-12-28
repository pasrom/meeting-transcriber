/// Call sites keep the name `Logger`. This alias is a declaration of the
/// Core module, so Swift's lookup prefers it over the imported `os.Logger`.
/// Other app modules need the same alias of their own: importing Core does
/// not give that precedence, and a file that also imports `os` then resolves
/// bare `Logger(` to `os.Logger`. FluidAudio also defines `AppLogger`, so
/// the underlying type stays `AppLogger`.
package typealias Logger = AppLogger
