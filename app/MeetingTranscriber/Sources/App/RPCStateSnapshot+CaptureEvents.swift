#if !APPSTORE
    import AudioTapLib

    // One entry of `/state`'s `channelHealth.events` (issue #1108). The
    // capture layer's typed event, flattened into a JSON object whose absent
    // keys do not apply to its kind.

    extension RPCStateSnapshot {
        struct CaptureEventEntry: Codable, Equatable {
            /// "mic" or "app".
            let channel: String
            /// engineStart, configurationChange, defaultInputChange, restart,
            /// stall, giveUp, pinnedDeviceUnavailable, silencePadding,
            /// muteToggled, deliveryUnrecovered, outputDeviceChange,
            /// resamplerRebuilt, writeFailed, writeResumed.
            let kind: String
            /// Seconds since the recording's capture session started, on a
            /// clock that counts through sleep; rounded to milliseconds.
            let wallSeconds: Double
            /// Seconds written to the channel's track at the event, where the
            /// channel knows it (the microphone); for `silencePadding` where
            /// the padding starts.
            let trackSeconds: Double?
            /// `restart` only: defaultInputChange, configurationChange,
            /// progressDeadlineRebuild, revival, retry, outputDeviceChange,
            /// silentTrackWatchdogRebuild, callAudioProcessAppeared,
            /// deliveryRateChange, deliveryMovedEngine, deliveryFallback,
            /// firstStartRecovery, configuredDeviceReturned.
            private(set) var reason: String?
            /// `pinnedDeviceUnavailable` only: absent, refused, notAdopted.
            private(set) var pinFailure: String?
            /// The device changes only: tokens that are equal for the same
            /// device within one recording and say nothing else.
            private(set) var deviceBefore: String?
            private(set) var deviceAfter: String?
            /// `engineStart`: `sampleRateAfter`, the hardware rate.
            /// `resamplerRebuilt`: both.
            private(set) var sampleRateBefore: Double?
            private(set) var sampleRateAfter: Double?
            /// `silencePadding` only.
            private(set) var paddingSeconds: Double?
            /// `writeFailed` only, see `CaptureEventDetail.writeFailed`.
            private(set) var errorCode: Int32?
            /// `writeResumed` only: how much of the track is silence instead.
            private(set) var lostSeconds: Double?
            /// `muteToggled` only; absent, not false, for every other kind.
            private(set) var muted: Bool? // swiftlint:disable:this discouraged_optional_boolean

            init(_ event: CaptureEvent) {
                channel = event.channel.rawValue
                kind = event.detail.kind
                wallSeconds = Self.milliseconds(event.wallSeconds)
                trackSeconds = event.trackSeconds.map(Self.milliseconds)
                switch event.detail {
                case let .engineStart(sampleRate):
                    sampleRateAfter = sampleRate

                case let .restart(why):
                    reason = why.rawValue

                case let .pinnedDeviceUnavailable(failure):
                    pinFailure = failure.rawValue

                case let .defaultInputChange(before, after), let .outputDeviceChange(before, after):
                    deviceBefore = before
                    deviceAfter = after

                case let .silencePadding(seconds):
                    paddingSeconds = Self.milliseconds(seconds)

                case let .muteToggled(isMuted):
                    muted = isMuted

                case let .resamplerRebuilt(before, after):
                    sampleRateBefore = before
                    sampleRateAfter = after

                case let .writeFailed(code):
                    errorCode = code

                case let .writeResumed(seconds):
                    lostSeconds = Self.milliseconds(seconds)

                case .configurationChange, .stall, .giveUp, .deliveryUnrecovered:
                    break
                }
            }

            private static func milliseconds(_ seconds: Double) -> Double {
                (seconds * 1000).rounded() / 1000
            }
        }
    }
#endif
