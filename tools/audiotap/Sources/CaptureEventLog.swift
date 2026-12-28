import CryptoKit
import Foundation
import os

/// Which capture channel an event belongs to.
public enum CaptureEventChannel: String, Sendable {
    case mic
    case app
}

/// Why a channel was restarted. The restart path did not carry a reason before
/// this log; each value names the decision point that launched the attempt.
public enum CaptureRestartReason: String, Sendable {
    /// The system's default input changed (microphone).
    case defaultInputChange
    /// The microphone in use changed: its rate or format, or it went away.
    case configurationChange
    /// The progress watchdog saw no buffer within an epoch's deadline and
    /// rebuilt the engine (microphone, issues #724, #706).
    case progressDeadlineRebuild
    /// A change of the input started a stalled microphone again.
    case revival
    /// A restart attempt that came back with an error is tried again. The
    /// event before it in the log says what launched the first attempt.
    case retry
    /// The system's default output changed (app).
    case outputDeviceChange
    /// The opt-in silent-track watchdog rebuilt the tap (app, issue #672).
    case silentTrackWatchdogRebuild
    /// The process that carries the app's call audio connected to Core Audio
    /// after the tap was built, so the tap was rebuilt with it (app, issue #1148).
    case callAudioProcessAppeared
    /// The delivery watch saw buffers arrive at a rate the engine was not
    /// started for and rebuilt it (microphone, issue #1107).
    case deliveryRateChange
    /// The delivery watch saw a run of exact zeros, or signal back after
    /// one, on a pinned engine that no longer stands as it started, and
    /// rebuilt it (microphone, issue #1107).
    case deliveryMovedEngine
    /// The delivery watch's last rebuild before its bound, brought up on the
    /// system default input for this once (microphone, issue #1107).
    case deliveryFallback
    /// The first start missed its deadline and then came back, so the
    /// microphone is started on a fresh engine (issue #1092).
    case firstStartRecovery
    /// The configured microphone can be opened again after an outage in which the
    /// recording ran on the system default (microphone).
    case configuredDeviceReturned
}

/// Why a configured microphone is not the one the recording is on.
public enum CapturePinFailure: String, Sendable {
    /// The configured device is not a live device (switched off, out of
    /// range, unplugged), so nothing was pinned.
    case absent
    /// The input unit refused the device.
    case refused
    /// The unit accepted the device and then reported another one.
    case notAdopted
}

/// What happened, with the fields that matter for that kind of event.
///
/// Device fields are tokens from `CaptureEventLog.deviceToken(forUID:)`,
/// never raw Core Audio UIDs: a Bluetooth UID carries the device's MAC
/// address, and the log ends up in `/state` and in CI artifacts.
public enum CaptureEventDetail: Equatable, Sendable {
    /// An engine was adopted, the first one or a restart's; the hardware
    /// sample rate it came up at.
    case engineStart(sampleRate: Double)
    /// An engine configuration change reached the handler, before it decided
    /// whether to restart.
    case configurationChange
    /// The system's default input changed, before the handler decided whether
    /// to restart.
    case defaultInputChange(deviceBefore: String?, deviceAfter: String?)
    /// A restart attempt was launched.
    case restart(CaptureRestartReason)
    /// The microphone was released for lack of audio.
    case stall
    /// The channel was abandoned for good.
    case giveUp
    /// The delivery watch reached its bound and keeps an engine whose
    /// buffers still show it delivering wrong (microphone, issue #1107).
    case deliveryUnrecovered
    /// The configured microphone is not in use; the recording is on the
    /// system default input.
    case pinnedDeviceUnavailable(CapturePinFailure)
    /// Silence written into the track to keep it aligned to wall time.
    case silencePadding(seconds: Double)
    /// The user muted or unmuted the microphone track.
    case muteToggled(muted: Bool)
    /// The system's default output changed.
    case outputDeviceChange(deviceBefore: String?, deviceAfter: String?)
    /// The app track's resampler was rebuilt for a new input rate.
    case resamplerRebuilt(rateBefore: Double, rateAfter: Double)
    /// The track could not be written to its file, for example because the
    /// disk is full. Once per outage; the code of its first failure, 0 when
    /// none was named: an `errno` for the app track, `AVAudioFile`'s for the
    /// microphone.
    case writeFailed(errorCode: Int32)
    /// The track has been written without a failure again for
    /// `TrackOutageLog.settledSeconds`; how much of it is silence instead.
    case writeResumed(lostSeconds: Double)

    /// The name `/state` gives this kind.
    public var kind: String {
        switch self {
        case .engineStart: "engineStart"
        case .configurationChange: "configurationChange"
        case .defaultInputChange: "defaultInputChange"
        case .restart: "restart"
        case .stall: "stall"
        case .giveUp: "giveUp"
        case .deliveryUnrecovered: "deliveryUnrecovered"
        case .pinnedDeviceUnavailable: "pinnedDeviceUnavailable"
        case .silencePadding: "silencePadding"
        case .muteToggled: "muteToggled"
        case .outputDeviceChange: "outputDeviceChange"
        case .resamplerRebuilt: "resamplerRebuilt"
        case .writeFailed: "writeFailed"
        case .writeResumed: "writeResumed"
        }
    }
}

/// One entry of the log.
public struct CaptureEvent: Equatable, Sendable {
    public let channel: CaptureEventChannel
    public let detail: CaptureEventDetail
    /// Seconds since the recording's capture session started (`begin()`, or
    /// the log's creation for a log no session began), on a monotonic clock
    /// that keeps counting through sleep.
    public let wallSeconds: Double
    /// Seconds of audio written to the channel's track when the event was
    /// recorded, where the channel knows it (the microphone). Differs from
    /// `wallSeconds` once a stall or a restart gap was bridged late, and is
    /// the clock mute times and padding are measured on. Stays 0 for a
    /// live-only microphone, which writes no file; `wallSeconds` is still set.
    public let trackSeconds: Double?

    public init(channel: CaptureEventChannel, detail: CaptureEventDetail, wallSeconds: Double, trackSeconds: Double?) {
        self.channel = channel
        self.detail = detail
        self.wallSeconds = wallSeconds
        self.trackSeconds = trackSeconds
    }
}

/// The events of one log, oldest first, and how many older ones the bound
/// pushed out.
public struct CaptureEventLogSnapshot: Equatable, Sendable {
    public let events: [CaptureEvent]
    public let dropped: Int
    /// The log's version when this was taken (`CaptureEventLog.version`), so
    /// a reader can skip a copy when nothing changed. Not part of equality:
    /// it says when the events were read, not what they are.
    public let version: Int

    public init(events: [CaptureEvent], dropped: Int, version: Int = 0) {
        self.events = events
        self.dropped = dropped
        self.version = version
    }

    public static let empty = Self(events: [], dropped: 0)

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.events == rhs.events && lhs.dropped == rhs.dropped
    }
}

/// A bounded ring of events: appending to a full ring overwrites the oldest
/// and counts it as dropped. Pure; `CaptureEventLog` puts it behind a lock.
struct CaptureEventRing {
    let capacity: Int
    private var storage: [CaptureEvent] = []
    /// Where the next event goes once the ring is full, which is also where
    /// the oldest one sits.
    private var next = 0
    private(set) var dropped = 0

    init(capacity: Int) {
        precondition(capacity > 0, "a ring holds at least one event")
        self.capacity = capacity
        storage.reserveCapacity(capacity)
    }

    mutating func append(_ event: CaptureEvent) {
        if storage.count < capacity {
            storage.append(event)
            return
        }
        storage[next] = event
        next = (next + 1) % capacity
        dropped += 1
    }

    /// Oldest first, in one allocation.
    var ordered: [CaptureEvent] {
        var events: [CaptureEvent] = []
        events.reserveCapacity(storage.count)
        events.append(contentsOf: storage[next...])
        events.append(contentsOf: storage[..<next])
        return events
    }
}

/// The capture events of one recording, shared by its two channels
/// (issue #1108).
///
/// Events come from the main queue (device listeners, restarts, mute), the
/// restart queues (engine bring-up, the stall bridge) and the audio delivery
/// queues (the microphone's tap block for a padding gap or a failed write, the app
/// IOProc's queue for a resampler rebuild or a failed write). Only decisions are
/// recorded, never a buffer: the delivery queues record only when they pad or
/// rebuild or when an outage of the file starts or ends, and a padding below `MicCaptureHandler.gapFillLogMinSeconds` is not recorded at
/// all. Each record holds an unfair lock for one append into preallocated
/// storage. A snapshot builds its ordered copy inside the lock, so the ring's
/// storage is never shared with a reader when a writer appends: an append
/// never copies the storage, and a writer waits at most for one copy of at
/// most `capacity` events.
///
/// The session seals the log when its recording stops, so a late caller (an
/// attempt that comes back after the stop, a bridge chunk that finishes
/// writing) records nothing into a log `/state` already reported as final.
///
/// Device UIDs are read only through `recordDeviceChange` and
/// `noteCurrentDevice`, which ask every channel's guard first: a HAL read on
/// the main queue while an attempt is in flight or after a give-up, on either
/// channel, can wait on a thread wedged in coreaudiod (issue #588) and stall
/// the whole app for one optional field. The event is recorded either way,
/// then without the device.
public final class CaptureEventLog: Sendable {
    public static let defaultCapacity = 200

    private struct State {
        var ring: CaptureEventRing
        /// The token of each channel's device as last seen, the "before" of
        /// its next device change.
        var lastDevice: [CaptureEventChannel: String] = [:]
        /// When the events are timed from, on `clock`.
        var origin: TimeInterval
        var sealed = false
        /// Bumped by every append and by `begin()`.
        var version = 0
        /// Each channel's "may I read a device now", registered by its handler.
        var deviceReadGuards: [@Sendable () -> Bool] = []
    }

    private let state: OSAllocatedUnfairLock<State>
    private let clock: @Sendable () -> TimeInterval
    private let capacity: Int
    /// Keys the device tokens. Random per log and never exported, so a token
    /// says whether two events name the same device within one recording and
    /// nothing else: not which device, and not whether two recordings saw the
    /// same one. A plain hash would not do, since a Bluetooth UID is a MAC
    /// address and the space of those is small enough to search.
    private let tokenKey = SymmetricKey(size: .bits256)

    public convenience init() {
        self.init(capacity: Self.defaultCapacity)
    }

    /// `clock` is in seconds on any monotonic scale; injected for tests.
    init(
        capacity: Int,
        clock: @escaping @Sendable () -> TimeInterval = CaptureEventLog.monotonicSeconds,
    ) {
        self.capacity = capacity
        state = OSAllocatedUnfairLock(initialState: State(ring: CaptureEventRing(capacity: capacity), origin: clock()))
        self.clock = clock
    }

    /// Seconds on `CLOCK_MONOTONIC`, which on macOS keeps counting while the
    /// machine sleeps, unlike `mach_absolute_time`.
    static func monotonicSeconds() -> TimeInterval {
        Double(clock_gettime_nsec_np(CLOCK_MONOTONIC)) / 1e9
    }

    public func record(_ channel: CaptureEventChannel, _ detail: CaptureEventDetail, trackSeconds: Double? = nil) {
        // The clock under the lock, so the events' times run in ring order.
        state.withLock { Self.append(channel, detail, at: clock(), trackSeconds: trackSeconds, to: &$0) }
    }

    /// Under the lock: nothing once sealed.
    private static func append(
        _ channel: CaptureEventChannel, _ detail: CaptureEventDetail, at now: TimeInterval,
        trackSeconds: Double?, to state: inout State,
    ) {
        guard !state.sealed else { return }
        state.ring.append(CaptureEvent(
            channel: channel, detail: detail, wallSeconds: now - state.origin, trackSeconds: trackSeconds,
        ))
        state.version += 1
    }

    /// A short token for a device UID, stable within this log. Nil for nil.
    public func deviceToken(forUID uid: String?) -> String? {
        guard let uid else { return nil }
        let mac = HMAC<SHA256>.authenticationCode(for: Data(uid.utf8), using: tokenKey)
        return "dev-" + mac.prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    /// The token as a log line shows it, `?` for a device that could not be
    /// read. A line that names a device takes this, or what `recordDeviceChange`
    /// returned, so the log and the events of one recording name it alike.
    func logToken(forUID uid: String?) -> String {
        deviceToken(forUID: uid) ?? "?"
    }

    /// Remember a channel's device without recording an event, so the first
    /// change has a "before". Called at the start of the recording; `read`
    /// runs only when `mayReadDevices` allows it.
    func noteCurrentDevice(_ channel: CaptureEventChannel, readingUID read: () -> String?) {
        guard let token = deviceToken(forUID: mayReadDevices ? read() : nil) else { return }
        state.withLock { $0.lastDevice[channel] = token }
    }

    /// Record that a channel's system default device changed, with the device
    /// last seen as "before" and the one `read` names as "after". `read` runs
    /// only when `mayReadDevices` allows it; otherwise "after" is nil.
    /// Returns the "after" it recorded, so a log line about the change needs no
    /// read of its own.
    @discardableResult
    func recordDeviceChange(
        _ channel: CaptureEventChannel, readingUID read: () -> String?, trackSeconds: Double? = nil,
    ) -> String? {
        let after = deviceToken(forUID: mayReadDevices ? read() : nil)
        return state.withLock { state in
            guard !state.sealed else { return nil }
            let before = state.lastDevice[channel]
            state.lastDevice[channel] = after
            let detail: CaptureEventDetail = switch channel {
            case .mic: .defaultInputChange(deviceBefore: before, deviceAfter: after)
            case .app: .outputDeviceChange(deviceBefore: before, deviceAfter: after)
            }
            Self.append(channel, detail, at: clock(), trackSeconds: trackSeconds, to: &state)
            return after
        }
    }

    /// From now on `record` and `recordDeviceChange` do nothing; what the
    /// log holds stays readable. Called when the recording stops.
    func seal() {
        state.withLock { $0.sealed = true }
    }

    /// Open the log for a recording: empty, unsealed, timed from now, without
    /// guards. Called when the session starts; a start builds both handlers
    /// anew after this, and each registers its guard.
    func begin() {
        let now = clock()
        state.withLock { state in
            let version = state.version + 1
            state = State(ring: CaptureEventRing(capacity: capacity), origin: now)
            state.version = version
        }
    }

    /// Whether a channel may read a device's UID on the main queue for this
    /// log now: only when every channel that registered a guard agrees,
    /// since the hazard is process-wide (see the type's note).
    var mayReadDevices: Bool {
        let guards = state.withLock { $0.deviceReadGuards }
        return guards.allSatisfy { $0() }
    }

    /// Register a channel's guard, by its handler at creation.
    func guardDeviceReads(_ mayRead: @escaping @Sendable () -> Bool) {
        state.withLock { $0.deviceReadGuards.append(mayRead) }
    }

    /// Changes with every event recorded and every `begin()`: a reader that
    /// saw this value already has the events.
    public var version: Int {
        state.withLock { $0.version }
    }

    public func snapshot() -> CaptureEventLogSnapshot {
        state.withLock { state in
            CaptureEventLogSnapshot(events: state.ring.ordered, dropped: state.ring.dropped, version: state.version)
        }
    }
}
