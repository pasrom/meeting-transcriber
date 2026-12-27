import Core
import Foundation
import Observation

/// A choice of output folder on its way into the settings.
///
/// "Delete old recordings" reaches only the recordings made with the folder in
/// use. Going back to an earlier one puts the recordings there back in its reach,
/// and those past the period are deleted right after. So such a choice asks
/// first, as switching deletion on does (`RecordingRetentionPeriodDraft`), and
/// the settings get the folder with the yes.
@MainActor
@Observable
final class OutputFolderChange {
    /// How many recordings a change to a folder (nil for the default one) would
    /// delete that the folder in use keeps out of reach, nil when that is unknown.
    typealias Count = (_ folder: URL?) -> Int?

    struct Question: RecordingDeletionQuestion {
        let folder: URL?
        let days: Int
        /// Nil when it could not be told.
        let count: Int?
    }

    private(set) var question: Question?
    private let countDeleted: Count

    init(countDeleted: @escaping Count) {
        self.countDeleted = countDeleted
    }

    /// Asks when the change deletes recordings, or could: an unknown count is no zero.
    func choose(_ folder: URL?, in settings: AppSettings) {
        let count = countDeleted(folder)
        guard count != 0 else {
            apply(folder, to: settings)
            return
        }
        question = Question(folder: folder, days: settings.recordingRetentionDays, count: count)
    }

    /// The answer yes, to the question that was asked. More recordings can be due
    /// by then, and they were not part of it, so it asks again with the new number.
    func confirm(_ question: Question, in settings: AppSettings) {
        if let asked = question.count {
            let count = countDeleted(question.folder)
            guard let count, count <= asked else {
                self.question = Question(folder: question.folder, days: settings.recordingRetentionDays, count: count)
                return
            }
        }
        apply(question.folder, to: settings)
    }

    /// Any other answer leaves the folder as it is.
    func cancel() {
        question = nil
    }

    private func apply(_ folder: URL?, to settings: AppSettings) {
        question = nil
        if let folder { settings.setCustomOutputDir(folder) } else { settings.clearCustomOutputDir() }
    }
}

extension OutputFolderChange.Question {
    var message: String {
        let what = days == 0
            ? "the processed ones will be deleted for good"
            : "those older than \(days) \(days == 1 ? "day" : "days") will be deleted for good"
        return "\u{201C}Delete old recordings\u{201D} is on. It also covers recordings that were made with this output folder before, and \(what)."
            + (count == nil ? " How many that is could not be determined." : "")
            + " Meeting notes and transcripts stay. To keep the recordings, cancel and switch it off in \(SettingID.recordingRetention.tab.location) first."
    }
}
