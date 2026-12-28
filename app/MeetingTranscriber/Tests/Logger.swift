import Core

/// The test target imports `os` next to Core. A declaration of this module
/// wins over the imported `os.Logger`. Importing Core alone does not: a
/// production file that imports both `os` and `Core` needs its own module
/// alias. The `Core.` prefix is required because FluidAudio also defines an
/// `AppLogger`.
typealias Logger = Core.AppLogger
