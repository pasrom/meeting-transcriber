import Audio
import Core
import Foundation
import Observation

/// How long one manual recording may run, and the offer to let it run on.
///
/// The limit is for a recording somebody forgot, above all one of the
/// microphone, which nothing else ends. It must not cut off one that is still
/// wanted, so shortly before the end the user is asked, in a notification and in
/// the menu. No answer keeps the limit: whoever forgot the recording does not
/// answer either.
@MainActor
@Observable
package final class ManualRecordingLimit {
    static let nearTitle = "Recording Stops Soon"
    static let reachedTitle = "Recording Stopped"

    /// When the recording stops by itself, set only while the offer stands.
    package private(set) var endsAt: Date?

    /// How long the recording may run in all.
    @ObservationIgnored private(set) var allowed: TimeInterval

    /// How long the recording runs already.
    private let elapsed: () -> TimeInterval
    /// What each yes adds: as much as the recording had at its start.
    private let extensionLength: TimeInterval
    @ObservationIgnored private var question: Task<Void, Never>?
    /// Offers made and the last one accepted, so each counts once, whether the
    /// yes comes from the notification, the menu or both.
    @ObservationIgnored private var offer = 0
    @ObservationIgnored private var acceptedOffer = 0

    init(_ duration: TimeInterval, elapsed: @escaping () -> TimeInterval) {
        self.elapsed = elapsed
        allowed = duration
        extensionLength = duration
    }

    /// Ask whether to go on, once until it is answered.
    func offerToContinue(endingAt end: Date, notifier: any AppNotifying) {
        guard endsAt == nil else { return }
        endsAt = end
        offer += 1
        let id = offer
        let body = nearBody(end)
        question = Task { [weak self] in
            let keeps = await notifier.offerToKeepRecording(title: Self.nearTitle, body: body)
            // Also when the offer was taken back meanwhile: the yes came first.
            if keeps { self?.accept(id) }
        }
    }

    /// The user's yes, from the notification or the menu. Nothing without an
    /// open offer, so a second one, or one that comes too late, adds no time.
    package func keepRecording() {
        guard endsAt != nil else { return }
        accept(offer)
    }

    private func accept(_ id: Int) {
        guard acceptedOffer < id else { return }
        acceptedOffer = id
        // A Mac that slept past the limit: counted from there, the yes could be
        // used up already.
        allowed = max(allowed, elapsed()) + extensionLength
        withdrawOffer()
    }

    /// Takes the offer back at its end and returns once its answer is known: a
    /// yes given in the last moment may still be on its way, and counts.
    func closeOffer() async {
        let open = question
        withdrawOffer()
        await open?.value
    }

    func withdrawOffer() {
        endsAt = nil
        question?.cancel()
        question = nil
    }

    private func nearBody(_ end: Date) -> String {
        "This recording stops at \(end.formatted(date: .omitted, time: .shortened)). Choose Keep Recording, here or in "
            + "the app's menu, for \(Self.text(extensionLength)) more. A recording you start yourself stops after "
            + "\(Self.text(extensionLength)), in case it was forgotten."
    }

    var reachedBody: String {
        "This recording reached its limit of \(Self.text(allowed)). What is said from now on is not recorded. "
            + "Start a new recording to go on."
    }

    private static func text(_ duration: TimeInterval) -> String {
        Duration.seconds(duration).formatted(
            .units(allowed: [.hours, .minutes], width: .wide).locale(Locale(identifier: "en_US")),
        )
    }
}
