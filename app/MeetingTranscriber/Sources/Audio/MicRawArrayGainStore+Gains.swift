import AudioTapLib
import Core
import Foundation

/// Reading and writing the earned gains. Apart from `MicRawArrayGainStore`
/// itself because the gain range and the settled gain come from AudioTapLib,
/// and `AppSettings`, which hands the store out, does not import it.
///
/// Every value is clamped into the controller's range on the way in and on the
/// way out, and one that is not a finite number is never written and never
/// read, so a bad entry can at worst start a call at a gain the controller could
/// have reached itself.
extension MicRawArrayGainStore {
    /// What `AudioCaptureConfiguration.micRawArrayStartGains` takes.
    package var startGains: [String: Float] {
        guard let stored = defaults.dictionary(forKey: Self.defaultsKey) else { return [:] }
        return stored.compactMapValues { value in
            (value as? Double).flatMap(Self.clamped)
        }
    }

    /// Keeps a recording's earned gain for its device, replacing the earlier
    /// one, and returns what was stored; nil, and nothing written, for a gain
    /// that is not a finite number.
    @discardableResult
    func remember(_ settled: MicRawArraySettledGain) -> Float? {
        guard let gainDB = Self.clamped(Double(settled.gainDB)) else { return nil }
        var stored = defaults.dictionary(forKey: Self.defaultsKey) ?? [:]
        stored[settled.deviceUID] = Double(gainDB)
        defaults.set(stored, forKey: Self.defaultsKey)
        return gainDB
    }

    /// In `Double`, then narrowed: a finite value beyond `Float`'s range
    /// would otherwise turn infinite in the conversion and be dropped
    /// instead of clamped.
    private static func clamped(_ gainDB: Double) -> Float? {
        guard gainDB.isFinite else { return nil }
        let range = AudioCaptureConfiguration.micRawArrayGainRangeDB
        return Float(min(Double(range.upperBound), max(Double(range.lowerBound), gainDB)))
    }
}
