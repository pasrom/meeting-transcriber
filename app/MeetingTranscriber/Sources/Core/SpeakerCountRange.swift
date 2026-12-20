// Bounds on the number of speakers a diarization run may find.
import Foundation

/// The speaker count a diarization run is asked for, as a minimum and a
/// maximum that are each optional: pyannote's `min_speakers`/`max_speakers`,
/// which FluidAudio's offline clustering takes as `withSpeakers(min:max:)`.
///
/// Neither bound set is automatic detection. Equal bounds ask for exactly that
/// many speakers. Otherwise FluidAudio re-clusters only when its own count
/// falls outside the range. That count includes clusters that keep residual
/// weight without winning a segment, so a maximum can now and then move a
/// result that looked in range up to the maximum; a minimum cannot.
///
/// Only the Offline diarizer honours it. Sortformer and Nemotron 3 count
/// speakers themselves and have no parameter for it.
package struct SpeakerCountRange: Equatable, Sendable {
    /// Fewest speakers to report, or nil for no lower bound.
    package let min: Int?
    /// Most speakers to report, or nil for no upper bound.
    package let max: Int?

    /// A bound below 1 is no bound. A minimum above the maximum is lowered to
    /// it, as FluidAudio does, so the range never asks for the impossible.
    init(min: Int?, max: Int?) {
        let upper = max.flatMap { $0 > 0 ? $0 : nil }
        let lower = min.flatMap { $0 > 0 ? $0 : nil }
        self.max = upper
        if let lower, let upper {
            self.min = Swift.min(lower, upper)
        } else {
            self.min = lower
        }
    }

    package static let auto = Self(min: nil, max: nil)

    package static func exactly(_ count: Int) -> Self {
        Self(min: count, max: count)
    }

    package var isAuto: Bool {
        min == nil && max == nil
    }

    /// The count both bounds agree on, or nil when they differ or are unset.
    package var exactCount: Int? {
        guard let min, min == max else { return nil }
        return min
    }

    /// This range with a new minimum. Raising the minimum past the maximum
    /// raises the maximum with it, so the bound the user picked wins.
    package func withMin(_ value: Int?) -> Self {
        let lower = Self(min: value, max: nil).min
        guard let lower, let max, lower > max else { return Self(min: lower, max: max) }
        return .exactly(lower)
    }

    /// This range with a new maximum. Lowering the maximum below the minimum
    /// lowers the minimum with it, so the bound the user picked wins.
    package func withMax(_ value: Int?) -> Self {
        Self(min: min, max: value)
    }

    /// Each bound lowered to `cap`, the most a diarizer mode can offer
    /// (`DiarizerMode.speakerCap`). An unset bound stays unset.
    package func clamped(toCap cap: Int) -> Self {
        Self(min: min.map { Swift.min($0, cap) }, max: max.map { Swift.min($0, cap) })
    }
}
