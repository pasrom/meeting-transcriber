import Foundation

/// What the volume holding a folder says about its free space.
///
/// Reading it can block for as long as the volume takes to answer, a network
/// folder above all, so nothing on the main thread reads one.
package struct VolumeSpace: Equatable, Sendable {
    /// The figure for important usage, which counts what macOS says it can purge
    /// for it, else the plain one when that is missing or 0: network and other
    /// non-APFS volumes report no figure for important usage.
    package let availableBytes: Int64
    /// What is free right now, without anything macOS would have to purge first.
    package let plainBytes: Int64
    package let volumeName: String?

    package init(availableBytes: Int64, plainBytes: Int64, volumeName: String?) {
        self.availableBytes = availableBytes
        self.plainBytes = plainBytes
        self.volumeName = volumeName
    }

    /// The volume of `url` or, while that does not exist, of its nearest
    /// existing ancestor. Nil when the volume gives no figure.
    package static func read(at url: URL) -> Self? {
        // A new URL value, since one keeps the resource values it has read.
        let folder = URL(fileURLWithPath: nearestExisting(url).path)
        let values = try? folder.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey, .volumeLocalizedNameKey,
        ])
        let important = values?.volumeAvailableCapacityForImportantUsage.flatMap { $0 > 0 ? $0 : nil }
        let plain = values?.volumeAvailableCapacity.map(Int64.init)
        guard let available = important ?? plain else { return nil }
        return Self(availableBytes: available, plainBytes: plain ?? available, volumeName: values?.volumeLocalizedName)
    }

    /// Whether both lie on one volume; false when either cannot be asked.
    package static func isSameVolume(_ lhs: URL, _ rhs: URL) -> Bool {
        guard let left = device(of: lhs), let right = device(of: rhs) else { return false }
        return left == right
    }

    private static func device(of url: URL) -> Int? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: nearestExisting(url).path)
        return attributes?[.systemNumber] as? Int
    }

    private static func nearestExisting(_ url: URL) -> URL {
        var probe = url
        while !FileManager.default.fileExists(atPath: probe.path), probe.pathComponents.count > 1 {
            probe.deleteLastPathComponent()
        }
        return probe
    }
}
