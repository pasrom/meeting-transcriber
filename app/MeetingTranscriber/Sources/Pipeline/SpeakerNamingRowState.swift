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
    /// The same for the people a program lists (`SpeakerNameSuggestions.participants`).
    package var listedExpanded: Set<String> = []
    /// Labels of the voices marked to be left out of the transcript. The names
    /// typed for them stay in `names`, for when they are unmarked.
    package var leftOut: Set<String> = []
    /// Kept because a row asks with every letter typed, and a meeting of hours
    /// has thousands of segments to go through.
    @ObservationIgnored private var passages: (transcript: UUID, byVoice: [String: [String]])?
    /// The speaker range the Re-run will ask for, as the two re-run menus set it.
    package var rerunRange: SpeakerCountRange

    /// Whether plain Return confirms what the rows hold.
    package var returnKeyGate = NamingReturnKeyGate()

    /// The naming data the rows are for (`SpeakerNamingData.revision`): a name that
    /// somebody suggested for another one belongs to another voice.
    package private(set) var revision: UUID?
    /// Labels of the fields the user deleted a name from, whoever it came from.
    private var emptied: Set<String> = []

    package init(names: [String: String], rerunRange: SpeakerCountRange, revision: UUID? = nil) {
        self.names = names
        self.revision = revision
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
    package func reset(names: [String: String], rerunRange: SpeakerCountRange, revision: UUID? = nil) {
        self.names = names
        self.revision = revision
        emptied.removeAll()
        leftOut.removeAll()
        knownExpanded.removeAll()
        listedExpanded.removeAll()
        self.rerunRange = rerunRange
    }

    /// What the user typed into a field.
    package func typed(_ name: String, for label: String) {
        if name.allSatisfy(\.isWhitespace), names[label]?.allSatisfy(\.isWhitespace) == false { emptied.insert(label) }
        names[label] = name
    }

    /// Takes the name on a button the user clicked. `revision` is that of the voices
    /// the button was made for: it can still be on screen when the rows are for others.
    package func use(_ name: String, for label: String, of revision: UUID) {
        guard revision == self.revision else { return }
        names[label] = name
    }

    // MARK: - Suggested names

    /// Takes all that `fillable` gives. Return confirms nothing until the user has
    /// done something else: a name may be in a row that is out of sight.
    package func useAll(_ suggestions: SpeakerNameSuggestions, known: [String]) {
        for label in fillable(suggestions, known: known) {
            names[label] = suggestions.names[label]
        }
        returnKeyGate.filled()
    }

    /// The voices one click may name together: those with an empty field and a
    /// suggestion. Not one the user emptied, which declined a name. Not one that is
    /// left out. And no name of a `known` speaker: a confirm can add the voice to that profile, for good, which
    /// should not happen to somebody the user did not look at.
    package func fillable(_ suggestions: SpeakerNameSuggestions, known: [String]) -> Set<String> {
        guard suggestions.revision == revision else { return [] }
        return Set(suggestions.names.filter { label, name in
            names[label]?.allSatisfy(\.isWhitespace) == true
                && !emptied.contains(label) && !leftOut.contains(label) && saved(name, among: known) == nil
        }.keys)
    }

    /// The saved speaker of this name. Else one whose name differs in upper and lower
    /// case: a confirm makes another profile then, which is something to look at too.
    package func saved(_ name: String, among known: [String]) -> String? {
        known.contains(name) ? name : known.first { $0.caseInsensitiveCompare(name) == .orderedSame }
    }
}
