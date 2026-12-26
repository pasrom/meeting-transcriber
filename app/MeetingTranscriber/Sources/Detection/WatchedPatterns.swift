import Core

/// The patterns a detector goes by. Finding a meeting follows the user's
/// current choice, so a change in "Apps to Watch" applies from the next poll.
/// A meeting already found is judged by the set it was found with, so turning
/// its app off does not end the recording, and the end of the call or the
/// start of the next one is still seen.
struct WatchedPatterns<Pattern> {
    /// Asked once per poll.
    let current: () -> [Pattern]
    /// The last find per `AppMeetingPattern.identity`, since two added apps can
    /// share a name. Never cleared: it is only about a meeting with the very
    /// same pattern, and a new find replaces it.
    private var foundWith: [String: (meeting: AppMeetingPattern, patterns: [Pattern])] = [:]

    init(_ current: @escaping () -> [Pattern]) {
        self.current = current
    }

    mutating func remember(_ patterns: [Pattern], for meeting: AppMeetingPattern) {
        foundWith[meeting.identity] = (meeting, patterns)
    }

    /// The current choice for a meeting this detector did not find itself,
    /// also when it goes by the name of one it did find.
    func judging(_ meeting: DetectedMeeting) -> [Pattern] {
        guard let found = foundWith[meeting.pattern.identity], found.meeting == meeting.pattern else { return current() }
        return found.patterns
    }
}
