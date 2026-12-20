import Foundation

/// The gain the raw-array boost earned per input device, kept between
/// recordings (issue #1090), so a call on the built-in mic's raw array starts
/// at the gain the last one settled at instead of climbing from the default
/// for half a minute.
///
/// Keyed by device UID because the offset of the raw array differs by
/// machine. Read when a recording starts and written after it stops, both on
/// the main actor; only while `AppSettings.boostQuietBuiltInMic` is on
/// (`DualSourceRecorder`). The reads and writes, with their clamping, are in
/// `MicRawArrayGainStore+Gains.swift`.
package struct MicRawArrayGainStore {
    package static let defaultsKey = "micRawArrayGainByDevice"
    package let defaults: UserDefaults
}
