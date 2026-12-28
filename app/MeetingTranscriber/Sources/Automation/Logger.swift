import Core

#if !APPSTORE
    /// Call sites keep the name `Logger`. A declaration of this module wins over
    /// the imported `os.Logger`. The `Core.` prefix is required because FluidAudio
    /// also defines an `AppLogger`.
    typealias Logger = Core.AppLogger
#endif
