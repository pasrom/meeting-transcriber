import Core
import Foundation
import Observation
import Pipeline

/// What is being typed or clicked as the retention period, kept out of
/// `AppSettings` until it counts: the first digit of 90 is a period too, and a
/// second after a change every recording past the period is deleted for good.
/// A change that would do that asks first, and the setting gets it with the yes,
/// so no pass, whatever starts it, can act on it before.
///
/// An object for the reason given on `WhisperKitCustomModelDrafts`.
@MainActor
@Observable
final class RecordingRetentionPeriodDraft {
    nonisolated static let allowedDays = 0 ... 3650

    /// How many recordings a pass would delete at once, nil when that is unknown.
    typealias Count = (RecordingRetentionSettings) -> Int?

    var text: String {
        didSet {
            guard text != oldValue else { return }
            refusal = nil
            // Typing over a period the stepper has not settled on withdraws it.
            if let pending, text != String(pending.days) { withdraw() }
        }
    }

    /// Why the last thing typed was not taken, until the next edit.
    private(set) var refusal: Refusal?
    /// A period that would delete, in view but not in the settings.
    private var pending: Pending?
    @ObservationIgnored private var settling: Task<Void, Never>?

    private let settleDelay: Duration
    private let countDeleted: Count

    enum Refusal {
        case noPeriod, notSwitchedOn, shorterWithoutReturn

        func text(days: Int) -> String {
            let needed = "Enter a whole number of days from \(allowedDays.lowerBound) to \(allowedDays.upperBound)"
            return switch self {
            case .noPeriod: "Not changed. \(needed)."
            case .notSwitchedOn: "Not switched on. \(needed), or switch it on again to use \(days)."
            case .shorterWithoutReturn: "Not changed. Press Return to use a shorter period."
            }
        }
    }

    /// Asked before recordings are deleted.
    struct Question: Equatable {
        let days: Int
        /// Nil when it could not be told.
        let count: Int?
    }

    private enum Pending {
        case settling(Int)
        case asking(Question)

        var days: Int {
            switch self {
            case let .settling(days): days
            case let .asking(question): question.days
            }
        }
    }

    init(settings: AppSettings, settleDelay: Duration = PipelineController.retentionSettleDelay, countDeleted: @escaping Count) {
        text = String(settings.recordingRetentionDays)
        self.settleDelay = settleDelay
        self.countDeleted = countDeleted
    }

    var question: Question? {
        if case let .asking(question) = pending { question } else { nil }
    }

    /// The period in view.
    func days(_ settings: AppSettings) -> Int {
        pending?.days ?? settings.recordingRetentionDays
    }

    /// On Return.
    func submit(to settings: AppSettings) {
        end(in: settings, deliberately: true)
    }

    /// When the field is left without it, also with its pane or window. While
    /// deletion is on, a shorter period deletes, and that takes Return.
    func leave(to settings: AppSettings) {
        // The question takes the keyboard from the window as well.
        guard pending == nil else { return }
        end(in: settings, deliberately: false)
    }

    /// The window is gone, and with it whoever could answer.
    func windowClosed(_ settings: AppSettings) {
        if pending == nil { leave(to: settings) } else { cancel(settings) }
    }

    /// Each click of the stepper. A shorter period waits until the clicks stop.
    func step(to days: Int, in settings: AppSettings) {
        withdraw()
        guard settings.recordingRetentionEnabled, days < settings.recordingRetentionDays else {
            change(settings, enabled: settings.recordingRetentionEnabled, days: days)
            return
        }
        text = String(days)
        pending = .settling(days)
        settling = Task { [weak self, settleDelay] in
            try? await Task.sleep(for: settleDelay)
            guard !Task.isCancelled else { return }
            self?.change(settings, enabled: settings.recordingRetentionEnabled, days: days)
        }
    }

    /// The period in view has to be the one that deletes, so what was typed is
    /// taken first. When it was no period, the old one is back in the field and
    /// nobody asked to delete by that, so the switch stays off once. That holds
    /// too when the click took the focus first and the field was put back by that.
    func switchDeletion(on isOn: Bool, in settings: AppSettings) {
        guard isOn else {
            change(settings, enabled: false, days: days(settings))
            return
        }
        guard refusal != .noPeriod, let typed else {
            putBack(settings, .notSwitchedOn)
            return
        }
        change(settings, enabled: true, days: typed)
    }

    /// The answer yes, to the question that was asked. More recordings can be due
    /// by then, and they were not part of it, so it asks again with the new number.
    func confirm(_ question: Question, in settings: AppSettings) {
        if let asked = question.count {
            let count = countDeleted(.init(enabled: true, days: question.days))
            guard let count, count <= asked else {
                pending = .asking(Question(days: question.days, count: count))
                return
            }
        }
        apply(settings, enabled: true, days: question.days)
    }

    /// Any other answer leaves the settings as they are.
    func cancel(_ settings: AppSettings) {
        guard pending != nil else { return }
        withdraw()
        text = String(settings.recordingRetentionDays)
    }

    /// Anything but a period puts the one that holds back into the field. "-30"
    /// too: the setting would take it for 0, which deletes everything.
    private func end(in settings: AppSettings, deliberately: Bool) {
        let days = settings.recordingRetentionDays
        // A note about the last attempt stays until something new is typed.
        guard text != String(days) else { return }
        guard let typed else {
            putBack(settings, .noPeriod)
            return
        }
        if typed < days, settings.recordingRetentionEnabled, !deliberately {
            putBack(settings, .shorterWithoutReturn)
        } else {
            change(settings, enabled: settings.recordingRetentionEnabled, days: typed)
        }
    }

    private var typed: Int? {
        Int(text.trimmingCharacters(in: .whitespaces)).flatMap { Self.allowedDays.contains($0) ? $0 : nil }
    }

    /// Asks when the change deletes recordings, or could: an unknown count is no zero.
    private func change(_ settings: AppSettings, enabled: Bool, days: Int) {
        let deletesMore = enabled && (!settings.recordingRetentionEnabled || days < settings.recordingRetentionDays)
        let count = deletesMore ? countDeleted(.init(enabled: enabled, days: days)) : 0
        guard count != 0 else {
            apply(settings, enabled: enabled, days: days)
            return
        }
        withdraw()
        text = String(days)
        pending = .asking(Question(days: days, count: count))
    }

    private func apply(_ settings: AppSettings, enabled: Bool, days: Int) {
        withdraw()
        if days != settings.recordingRetentionDays { settings.recordingRetentionDays = days }
        if enabled != settings.recordingRetentionEnabled { settings.recordingRetentionEnabled = enabled }
        text = String(days)
        refusal = nil
    }

    private func withdraw() {
        settling?.cancel()
        settling = nil
        pending = nil
    }

    private func putBack(_ settings: AppSettings, _ reason: Refusal) {
        text = String(settings.recordingRetentionDays)
        refusal = reason
    }
}

/// The words of the question.
extension RecordingRetentionPeriodDraft.Question {
    var title: String {
        switch count {
        case nil: "Delete old recordings?"
        case 1: "Delete 1 old recording?"
        case let count?: "Delete \(count) old recordings?"
        }
    }

    var message: String {
        let age = "older than \(days) \(days == 1 ? "day" : "days")"
        let what = if let count {
            (count == 1 ? "The recording " : "The recordings ")
                + (days == 0
                    ? "will be deleted for good. With 0 days, that happens right after processing."
                    : "\(count == 1 ? "is" : "are") \(age) and will be deleted for good.")
        } else {
            (days == 0 ? "Every processed recording" : "Recordings \(age)")
                + " will be deleted for good. How many that is could not be determined."
        }
        return what + " Meeting notes and transcripts stay."
    }

    var confirmTitle: String {
        switch count {
        case nil: "Delete Recordings"
        case 1: "Delete 1 Recording"
        case let count?: "Delete \(count) Recordings"
        }
    }
}
