import Foundation

extension Error {
    /// What a log line may say about this error with `privacy: .public`: the text of an
    /// error made in this package, which names a call and its status, and only domain
    /// and code of any other, whose text can name the recording's file, and of the errors
    /// underneath it. The app's own `Error.logText` knows this package by its domains.
    var logText: String {
        let error = self as NSError
        let isOwn = self is MicCaptureError || self is MicInputError || self is AudioTapInstallError
            || error.domain == AppAudioCapture.errorDomain
        if isOwn { return error.localizedDescription }
        let underlying = (error.userInfo[NSUnderlyingErrorKey] as? any Error).map { " <- \($0.logText)" }
        return "\(error.domain) \(error.code)" + (underlying ?? "")
    }
}
