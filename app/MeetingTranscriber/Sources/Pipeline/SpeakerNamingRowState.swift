import Core
import Foundation

// Row state for the speaker-naming dialog, held as a reference type so a
// row's write is observable from outside the view.
import Observation

/// Per-presentation state of the naming dialog: the rows, keyed by speaker
/// label throughout, and the range the Re-run will ask for.
///
/// Label, never row position. The rows are identified by label
/// (`ForEach(speakers, id: \.label)`) and a label's sorted position moves
/// between jobs, which is the crash of issue #700.
///
/// One `@Observable` object rather than one `@State` per field, because a
/// `@State` write from a ViewInspector tap is unobservable: the measurement and
/// the alternatives it rules out are in docs/architecture/gui-testing.md, rung 2.
/// With the state in an object, the object a test holds is the object the
/// action writes to, which is what `SpeakerNamingRowWritesTests` asserts on.
@Observable
@MainActor
package final class SpeakerNamingRowState {
    /// What each row's name field holds, keyed by speaker label.
    package var names: [String: String]
    /// Labels of the rows showing the full known-names list instead of the
    /// top-N ranked subset.
    package var knownExpanded: Set<String> = []
    /// Labels of the voices marked to be left out of the transcript. The names
    /// typed for them stay in `names`, for when they are unmarked.
    package var leftOut: Set<String> = []
    /// Kept because a row asks with every letter typed, and a meeting of hours
    /// has thousands of segments to go through.
    @ObservationIgnored private var passages: (transcript: UUID, byVoice: [String: [String]])?
    /// The speaker range the Re-run will ask for, as the two re-run menus set it.
    package var rerunRange: SpeakerCountRange

    package init(names: [String: String], rerunRange: SpeakerCountRange) {
        self.names = names
        self.rerunRange = rerunRange
    }

    /// What the voice `label` says in `transcript`.
    package func passages(of label: String, in transcript: PipelineQueue.SpeakerNamingData.TranscriptSource) -> [String] {
        if passages?.transcript != transcript.id {
            passages = (transcript.id, transcript.segments.passagesByVoice())
        }
        return passages?.byVoice[label] ?? []
    }

    /// Re-seed for a new presentation: another job, or the same job re-diarized.
    ///
    /// Mutates in place rather than the view assigning a fresh object, because
    /// `nameBinding(for:)` hands each field a binding that captures this object
    /// and SwiftUI keeps that binding until the field's next update. Replacing
    /// the object would leave the fields on screen writing into the one nobody
    /// reads any more.
    ///
    /// One call because the two halves must move together. Expansion is
    /// collapsed rather than carried over: the next presentation's known-names
    /// list is a different list, so a row left expanded would be expanded
    /// against names the user never chose to see.
    package func reset(names: [String: String], rerunRange: SpeakerCountRange) {
        self.names = names
        leftOut.removeAll()
        knownExpanded.removeAll()
        self.rerunRange = rerunRange
    }
}
