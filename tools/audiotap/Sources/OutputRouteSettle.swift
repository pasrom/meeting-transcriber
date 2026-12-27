import CoreAudio
import Foundation

/// What the default output looked like at one moment. Nil and 0 stand for
/// what CoreAudio did not answer.
struct OutputRouteReading: Equatable, Sendable {
    var deviceID: AudioObjectID?
    var transport: UInt32?
    var nominalRate: Int
    /// The device's stream format, 0 for a device that does not answer it.
    var streamRate: Int

    var isBluetooth: Bool {
        isBluetoothTransport(transport)
    }
}

func isBluetoothTransport(_ transport: UInt32?) -> Bool {
    transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
}

/// Decides when a Bluetooth output has the rate that opening the headset's
/// microphone leaves it at, so that the app tap can be built on it (issue #693).
///
/// Opening the input takes a headset from its music profile (44.1 or 48 kHz)
/// to its call profile (16 or 24 kHz). A tap started before that change and
/// without a first IO cycle may never deliver. Nothing announces the change,
/// and the output is as steady before it as after, so how long "steady" has to
/// last depends on the rate: at a call rate the change has come, at a music
/// rate it may still be ahead, or, on a headset that keeps its rate, never come.
/// A Bluetooth LE device may play music at a call's rate, so its rate says nothing.
///
/// Settled is the rate, not the headset. In 29 of 30 measured starts the
/// microphone still had its hole and the aggregate did not run yet when the
/// tap was built, but it was built at the final rate: no other change followed.
///
/// The microphone's first block is not the signal, though it looks like one.
/// With `AVAudioEngine` on a simulated headset it came after the change in
/// every run. The input that replaced it delivers from about 0.1 s after the
/// start on that headset, before the change in 29 of 30 starts, and then has a
/// hole of about 0.7 s.
struct OutputRouteSettle {
    /// Measured on one simulated headset (macOS 27), no other: the change came
    /// 0.06 to 1.02 s after the input was opened through `AVAudioEngine` (200
    /// changes), and 0.13 to 1.19 s after `start()` with today's input (60),
    /// 0.65 s at the median. The slowest was with the tap built at once; with
    /// the wait it was 0.93 s. None of 30 taps built by this rule stayed
    /// silent; all of them were let go by `callRate`, so `musicRate` and
    /// `bound` (1.2 and 2 s then) decided none and are chosen, not measured.
    struct Limits: Equatable, Sendable {
        /// How long an output at a call rate, or off Bluetooth, has to stay the same.
        var callRate: TimeInterval = 0.2
        /// The same at a music rate: 0.8 s past the slowest change measured. A
        /// tap built too early is lost for the recording, and a headset that
        /// keeps its rate pays with this much of the app track's start.
        var musicRate: TimeInterval = 2
        /// After this the tap is built on whatever there is.
        var bound: TimeInterval = 3
        var poll: TimeInterval = 0.05
    }

    enum Verdict: Equatable {
        case settled
        case timedOut
    }

    /// Below every rate a classic Bluetooth headset plays music at, above
    /// those of a call.
    static let lowestMusicRate = 44100

    var limits = Limits()
    private var last: (reading: OutputRouteReading, since: TimeInterval)?

    init(limits: Limits = Limits()) {
        self.limits = limits
    }

    /// `time` in seconds since the wait began, right after the input was
    /// opened. Nil: keep waiting.
    mutating func observe(_ reading: OutputRouteReading, at time: TimeInterval) -> Verdict? {
        if last?.reading != reading { last = (reading, time) }
        let steady = time - (last?.since ?? time)
        if reading.deviceID != nil, reading.nominalRate > 0 {
            let mayStillChange = reading.isBluetooth
                && (reading.nominalRate >= Self.lowestMusicRate || reading.transport == kAudioDeviceTransportTypeBluetoothLE)
            if steady >= (mayStillChange ? limits.musicRate : limits.callRate) { return .settled }
        }
        return time >= limits.bound ? .timedOut : nil
    }
}
