#if !APPSTORE
    // The `channelHealth` object of `/state`, split out of RPCStateSnapshot.swift
    // when that file reached the 600-line cap.

    extension RPCStateSnapshot {
        struct ChannelHealth: Codable {
            let micSilent: Bool
            let appSilent: Bool
            /// True while *both* channels have been below silence threshold
            /// continuously past the debounce window: the failure mode
            /// `ChannelHealthMonitor` intentionally ignores (symmetric
            /// silence). Surfaced separately so e2e drivers can assert on
            /// the polling chain wired up to `SilentRecordingMonitor`
            /// without screenshot OCR.
            let recordingSilent: Bool

            /// The app tap's noise-floor verdict (issue #699), live and
            /// uncorroborated: `appFault` says "noiseFloor" only once the
            /// microphone showed the call is live, and keeps saying it after
            /// this clears.
            let appNoiseFloorOnly: Bool

            /// Live, as of the last tick (issue #1090): the microphone session
            /// in use is on the built-in mic's raw array. False again after a
            /// restart back to 1ch; the notice follows a recording-long latch
            /// instead. Not a fault, so never in `micFault`.
            let micRawArray: Bool

            /// The capture fault reported for each channel in this recording:
            /// "noBuffers", "digitalSilence", "gaveUp", "rebuildsExhausted",
            /// "noiseFloor" and "missesRunningCall" (the app channel only),
            /// "stalled" and "deliveryUnrecovered" (the microphone only),
            /// "diskFull" and "writeFailed", or absent when the channel is
            /// fine.
            /// The one reported last: a fault is not taken back when the
            /// channel recovers, except a stall, and a later one replaces
            /// it. That a write failed is still in `captureEvents` then.
            /// Distinct from `micSilent` / `appSilent`, which say only that
            /// one channel is quieter than the other and are true of a muted
            /// microphone, a quiet room and a dead tap alike.
            let micFault: String?
            let appFault: String?

            /// The evidence behind the verdict: how long each channel has gone
            /// without a buffer, and without one carrying signal. Absent means
            /// never, which is not the same as long ago.
            /// The levels the last poll read, in dBFS. What the tint is
            /// decided from, and absent before the first tick of a recording.
            let micLevelDBFS: Double?
            /// Whether the user muted the mic in the recording. The level above
            /// stays the real one, as the health checks see it, so a muted mic
            /// does not read as a dead one; only the track is silenced.
            let micMuted: Bool
            let appLevelDBFS: Double?

            let micSecondsSinceLastBuffer: Double?
            let micSecondsSinceLastEnergy: Double?
            let appSecondsSinceLastBuffer: Double?
            let appSecondsSinceLastEnergy: Double?

            /// How often the microphone was released for lack of audio in this
            /// recording (issues #724, #706), every failed revival included.
            /// `micFault` says "stalled" while it is released; this says how
            /// often, since each stall is told anew. Absent before the first
            /// tick of a recording.
            let micStallCount: Int?

            /// How often the microphone capture gave up for good in this
            /// recording: a restart attempt that never returned, a restart
            /// retry budget that ran out, or a first start that timed out
            /// while the app track went on. 0 or 1 today, since a give-up ends
            /// the microphone for the rest of the recording. Unlike every
            /// other key here it outlives the stop: a driver reads it after
            /// the recording ended, and it counts a give-up the last tick
            /// never saw. Cleared when the next recording attempt reaches the recorder factory; absent before
            /// its first tick.
            let micGiveUpCount: Int?

            /// What the capture did in this recording, oldest first (issue
            /// #1108): at most `CaptureEventLog.defaultCapacity` entries, the
            /// oldest dropped first and counted in `eventsDropped`. Kept and
            /// cleared like `micGiveUpCount`; absent before the first tick.
            /// Device fields are tokens, never device UIDs. Optional because
            /// "not looked at yet" is not "nothing happened".
            let events: [CaptureEventEntry]? // swiftlint:disable:this discouraged_optional_collection
            let eventsDropped: Int?

            static let inactive = Self(
                micSilent: false,
                appSilent: false,
                recordingSilent: false,
                appNoiseFloorOnly: false,
                micRawArray: false,
                micFault: nil,
                appFault: nil,
                micLevelDBFS: nil,
                micMuted: false,
                appLevelDBFS: nil,
                micSecondsSinceLastBuffer: nil,
                micSecondsSinceLastEnergy: nil,
                appSecondsSinceLastBuffer: nil,
                appSecondsSinceLastEnergy: nil,
                micStallCount: nil,
                micGiveUpCount: nil,
                events: nil,
                eventsDropped: nil,
            )
        }
    }
#endif
