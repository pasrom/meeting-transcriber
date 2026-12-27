import AppKit

/// The question before Generate Meeting Notes from Transcript makes notes for
/// transcripts that already have some.
struct ExistingNotesQuestion {
    let transcripts: [URL]
    /// Whether other transcripts of the same pick are queued already. Then the
    /// answer no only leaves these out, and "Cancel" would promise more.
    let othersGoOn: Bool

    /// So that a pick of a whole folder does not make the alert taller than the screen.
    static let maxListed = 8

    var title: String {
        transcripts.count == 1
            ? "\"\(transcripts[0].lastPathComponent)\" already has meeting notes"
            : "\(transcripts.count) of the transcripts already have meeting notes"
    }

    var message: String {
        let promise = "Existing notes stay as they are. New ones are made from the transcript as it is now "
            + "and saved next to them in a file of their own."
        guard transcripts.count > 1 else { return promise }
        let listed = transcripts.prefix(Self.maxListed).map(\.lastPathComponent)
        let more = transcripts.count - listed.count
        return (listed + (more > 0 ? ["and \(more) more"] : [])).joined(separator: "\n") + "\n\n" + promise
    }

    @MainActor
    func ask() -> Bool {
        makeAlert().runModal() == .alertFirstButtonReturn
    }

    @MainActor
    func makeAlert() -> NSAlert {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        let confirm = alert.addButton(withTitle: transcripts.count == 1 ? "Make New Notes" : "Make New Notes for All \(transcripts.count)")
        let skip = alert.addButton(withTitle: !othersGoOn ? "Cancel" : transcripts.count == 1 ? "Skip" : "Skip These")
        skip.keyEquivalent = "\u{1b}"
        // One key press must not start a model run per file.
        if transcripts.count > 1 { confirm.keyEquivalent = "" }
        return alert
    }
}
