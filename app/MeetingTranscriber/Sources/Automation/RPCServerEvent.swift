#if !APPSTORE
    import Network

    /// What a started `DebugRPCServer` tells its owner.
    package enum RPCServerEvent: Equatable {
        /// Listening, with its token in the file.
        case listening
        /// Down, and it stays down.
        case failed(RPCServerFailure)
    }

    /// Why the server is not running, as far as it makes a difference to the user.
    package enum RPCServerFailure: Equatable, Sendable {
        /// Another program listens there, a second build of the app included.
        case portInUse
        case other

        init(_ error: any Error) {
            if case .posix(.EADDRINUSE) = error as? NWError { self = .portInUse } else { self = .other }
        }
    }
#endif
