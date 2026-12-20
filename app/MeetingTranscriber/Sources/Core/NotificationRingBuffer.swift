#if !APPSTORE
    import Foundation
    import os

    /// Bounded, thread-safe log of the most recent notifications the app posted.
    ///
    /// Recorded at the single `NotificationManager.notify(...)` chokepoint so every
    /// caller (pipeline callbacks, `WatchLoop`, channel-health, permission-health,
    /// sidecar-write failures, ...) is captured without touching call sites, and
    /// read by the dev-only debug RPC `/state.notifications` snapshot. That surface
    /// makes user-facing warning paths observable to E2E assertions, which today
    /// cannot see a posted `UNUserNotification` from outside the process.
    ///
    /// The whole type is `#if !APPSTORE`: its only reader is the debug RPC, so the
    /// sandboxed App Store variant doesn't retain notification strings it can
    /// never serve.
    ///
    /// `@unchecked Sendable`: `notify(...)` is invoked from arbitrary actors and
    /// framework queues, so the entry array is guarded by an `OSAllocatedUnfairLock`
    /// (same pattern as `LevelPublisher`).
    package final class NotificationRingBuffer: @unchecked Sendable {
        package struct Entry: Equatable {
            package let title: String
            package let body: String
            package let postedAt: Date
            /// Whether the app handed this notification to
            /// `UNUserNotificationCenter`. `false` means it only *decided* to
            /// notify and nothing was posted at all (no bundle / `setUp()` never
            /// ran).
            ///
            /// Named for what it can prove. It is emphatically NOT "the user saw
            /// it": macOS still decides whether to render anything, and under a
            /// Focus mode or an alert style of None a posted notification is
            /// never shown. An earlier `delivered` claimed exactly that, and
            /// 31 of 31 entries on the reported machine were flagged true while
            /// the user saw none of them. Read the presentation settings
            /// (`NotificationVisibility`) for the visibility half.
            package let posted: Bool
        }

        /// Most entries retained; oldest evicted first once exceeded.
        static let defaultCapacity = 50

        private let capacity: Int
        private let now: @Sendable () -> Date
        private let state = OSAllocatedUnfairLock<[Entry]>(initialState: [])

        /// `capacity` and `now` are injectable so the eviction/timestamp behaviour is
        /// unit-testable without posting the full 50 entries or leaning on wall-clock.
        package init(capacity: Int = NotificationRingBuffer.defaultCapacity, now: @escaping @Sendable () -> Date = { Date() }) {
            precondition(capacity > 0, "NotificationRingBuffer capacity must be positive")
            self.capacity = capacity
            self.now = now
        }

        /// Append a notification the app decided to send, dropping the oldest if
        /// over capacity.
        package func record(title: String, body: String, posted: Bool) {
            state.withLock { entries in
                entries.append(Entry(title: title, body: body, postedAt: now(), posted: posted))
                if entries.count > capacity {
                    entries.removeFirst(entries.count - capacity)
                }
            }
        }

        /// Snapshot of retained entries in chronological order (newest last), the
        /// same ordering the RPC `notifications` array contracts.
        package var entries: [Entry] {
            state.withLock { $0 }
        }
    }
#endif
