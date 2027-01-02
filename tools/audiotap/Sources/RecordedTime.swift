import Foundation

/// The wall clock and the host clock, read together.
struct ClockReading: Equatable {
    let date: Date
    /// `mach_absolute_time`, the clock the buffers are stamped with.
    let ticks: UInt64

    static func now() -> Self {
        Self(date: Date(), ticks: mach_absolute_time())
    }
}

/// Both clocks at the start and at the end of a recording, to tell at which
/// time of day something on its tracks happened.
///
/// The tracks follow the host clock, which stands still while the Mac sleeps.
/// After a sleep every second of them belongs to a later time of day than the
/// start says, and nothing in the files says from where on. So a recording in
/// which the clocks moved apart has no time of day at all, rather than one that
/// is right for its first part. A wall clock that was set meanwhile looks the
/// same and is treated the same.
struct RecordedTime {
    /// How far two times that should be the same may be apart. Chosen: less would
    /// refuse a long recording on a Mac whose clock runs 0.005 % off, which is
    /// half a second in three hours. So a start can be wrong by as much.
    static let tolerance: TimeInterval = 1

    let start: ClockReading
    let end: ClockReading

    /// By how much more the wall clock moved than the host clock.
    var drift: TimeInterval {
        end.date.timeIntervalSince(start.date) - (machTicksToSeconds(end.ticks) - machTicksToSeconds(start.ticks))
    }

    /// When the file of a track begins. `fileStart` is the host time of its first
    /// sample, `firstBuffer` the ticks at which the first buffer of the track
    /// came, whether or not it reached the file.
    ///
    /// Nil without one of them, for a recording the clocks moved apart in, and
    /// for a time outside the recording, which is no real one. Also when the two
    /// are apart: audio was lost before the file had any, and the offset between
    /// the tracks, which is made from the first buffers, does not know it.
    func date(ofFileStart fileStart: Double?, firstBuffer: UInt64) -> Date? {
        let (began, ended) = (machTicksToSeconds(start.ticks), machTicksToSeconds(end.ticks))
        guard let fileStart, firstBuffer > 0, abs(drift) <= Self.tolerance, (began ... max(began, ended)).contains(fileStart),
              abs(machTicksToSeconds(firstBuffer) - fileStart) <= Self.tolerance
        else { return nil }
        return start.date.addingTimeInterval(fileStart - began)
    }
}
