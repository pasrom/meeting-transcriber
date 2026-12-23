#if !APPSTORE
    import Foundation

    /// A file a hook finds in its working folder. The app copies it there at
    /// every start.
    package struct HookFileCopy: Equatable, Sendable {
        /// Relative to the working folder. Part of the contract.
        package let path: String
        /// Without a link on the way, or the copy fails.
        package let source: URL
        /// What it is called when the user is told that it could not be copied.
        let label: String
    }
#endif
