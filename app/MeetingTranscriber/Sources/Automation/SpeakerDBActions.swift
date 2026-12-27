#if !APPSTORE
    import Foundation

    // MARK: - Speaker DB action types

    package enum SpeakerActionOutcome: String {
        case ok
        case noop
        case merged
        case notFound
        case invalid
        /// The speaker DB could not be read or written, so nothing changed.
        /// Not `notFound`: a DB that was never read says nothing about whether
        /// the speaker is in it.
        case notSaved
        /// The speaker DB was damaged, set aside and replaced by the profiles
        /// that could still be read (none, if it did not decode at all), and
        /// the action found nothing to act on among them. Not `notFound`
        /// either: the name may well be in the set-aside copy.
        case dbReset

        /// `notFound` is a 404, `invalid` a 400, `notSaved` a 503, `dbReset` a
        /// 409, everything else a 200 with the outcome in the body.
        var response: HTTPResponse {
            switch self {
            case .notFound:
                HTTPResponse.notFound()

            case .invalid:
                HTTPResponse.badRequest()

            case .notSaved:
                HTTPResponse.serviceUnavailable(
                    "speaker database could not be read or written; nothing was changed\n",
                )

            case .dbReset:
                HTTPResponse(
                    status: 409, reason: "Conflict",
                    body: Data(
                        ("speaker database was damaged and set aside; only the profiles that could "
                            + "still be read were kept, and the action found nothing to act on among them\n").utf8,
                    ),
                    contentType: "text/plain",
                )

            case .ok, .noop, .merged:
                HTTPResponse.ok(body: Data(#"{"outcome":"\#(rawValue)"}"#.utf8), contentType: "application/json")
            }
        }
    }

    /// Default `.noop` rejects every request so tests and dry-launches can't
    /// accidentally mutate state — wire real closures explicitly when starting.
    /// `@MainActor`-isolated closures so the struct is `Sendable` (every
    /// invocation happens on MainActor anyway — RPC routing is itself
    /// MainActor-bound — so the isolation doesn't change call-site semantics).
    package struct SpeakerDBActions {
        let rename: @MainActor (String, String) -> SpeakerActionOutcome
        let delete: @MainActor (String) -> SpeakerActionOutcome
        let merge: @MainActor (String, String) -> SpeakerActionOutcome
        /// Insert a synthetic speaker with a random embedding. Test-only path
        /// — production never calls this.
        let seed: @MainActor (String) -> SpeakerActionOutcome

        package init(
            rename: @escaping @MainActor (String, String) -> SpeakerActionOutcome,
            delete: @escaping @MainActor (String) -> SpeakerActionOutcome,
            merge: @escaping @MainActor (String, String) -> SpeakerActionOutcome,
            seed: @escaping @MainActor (String) -> SpeakerActionOutcome,
        ) {
            self.rename = rename
            self.delete = delete
            self.merge = merge
            self.seed = seed
        }

        static let noop = Self(
            rename: { _, _ in .invalid },
            delete: { _ in .invalid },
            merge: { _, _ in .invalid },
            seed: { _ in .invalid },
        )
    }

#endif
