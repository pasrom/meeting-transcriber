import AppKit
import SwiftUI

/// What is asked before a change of the settings deletes recordings.
protocol RecordingDeletionQuestion: Equatable {
    /// Nil when it could not be told.
    var count: Int? { get }
    var message: String { get }
}

extension RecordingDeletionQuestion {
    var title: String {
        switch count {
        case nil: "Delete old recordings?"
        case 1: "Delete 1 old recording?"
        case let count?: "Delete \(count) old recordings?"
        }
    }

    var confirmTitle: String {
        switch count {
        case nil: "Delete Recordings"
        case 1: "Delete 1 Recording"
        case let count?: "Delete \(count) Recordings"
        }
    }
}

/// The question before recordings are deleted, as a sheet on the window of the
/// row it is put behind. AppKit's alert, because SwiftUI's gives Cancel either
/// Return or Escape, and both have to be a no here.
struct RecordingRetentionQuestionAlert<Question: RecordingDeletionQuestion>: NSViewRepresentable {
    let question: Question?
    let answer: (Question, _ deletes: Bool) -> Void

    @MainActor
    final class Coordinator {
        fileprivate var shown: Question?
        fileprivate var alert: NSAlert?

        fileprivate func dismiss() {
            guard let window = alert?.window else { return }
            alert = nil
            window.sheetParent?.endSheet(window)
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context _: Context) -> NSView {
        NSView()
    }

    func updateNSView(_ view: NSView, context: Context) {
        let coordinator = context.coordinator
        guard coordinator.shown != question else { return }
        coordinator.shown = question
        coordinator.dismiss()
        guard let question else { return }
        // Not from within an update of the view.
        DispatchQueue.main.async { [weak view, answer] in
            guard coordinator.shown == question else { return }
            guard let window = view?.window else {
                answer(question, false)
                return
            }
            let alert = Self.makeAlert(question)
            coordinator.alert = alert
            alert.beginSheetModal(for: window) { response in
                guard coordinator.alert === alert else { return }
                coordinator.alert = nil
                answer(question, response == .alertFirstButtonReturn)
            }
            Self.giveBothKeysToCancel(of: alert)
        }
    }

    static func dismantleNSView(_: NSView, coordinator: Coordinator) {
        coordinator.shown = nil
        coordinator.dismiss()
    }

    private static func makeAlert(_ question: Question) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = question.title
        alert.informativeText = question.message
        alert.addButton(withTitle: question.confirmTitle).hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        return alert
    }

    /// Once it is shown, since showing it sets the keys. With a destructive
    /// button AppKit leaves Return without one, but two buttons must never share
    /// it, so that is made sure of here. A button has one key, so a
    /// second one that nobody sees passes Escape on.
    private static func giveBothKeysToCancel(of alert: NSAlert) {
        alert.buttons[0].keyEquivalent = ""
        let cancel = alert.buttons[1]
        cancel.keyEquivalent = "\r"
        let escape = NSButton(title: "", target: cancel, action: #selector(NSButton.performClick))
        escape.keyEquivalent = "\u{1b}"
        escape.frame = .zero
        escape.refusesFirstResponder = true
        escape.setAccessibilityElement(false)
        alert.window.contentView?.addSubview(escape)
    }
}
