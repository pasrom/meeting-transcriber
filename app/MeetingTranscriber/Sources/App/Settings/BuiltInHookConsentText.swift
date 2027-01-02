#if !APPSTORE
    import Automation
    import Core

    /// What the user agrees to with a ready-made hook: what its script sends or
    /// writes with these settings. A test runs the scripts and compares.
    ///
    /// Whoever changes what one of these says a hook does also raises
    /// `BuiltInHookKind.consent`, so that everybody is asked again.
    struct BuiltInHookConsentText: Equatable {
        let title: String
        let paragraphs: [String]

        init(_ draft: BuiltInHookDraft) {
            switch draft.settings {
            case let .copyNotes(folder, transcript):
                title = Self.folderTitle(folder)
                paragraphs = [
                    transcript ? Self.notesAndTranscriptCopied : Self.notesCopied, Self.copiedNames,
                    transcript ? Self.newPairs : Self.newFiles, Self.whoGetsThem, Self.memory,
                ]

            case let .obsidian(folder):
                title = Self.folderTitle(folder)
                paragraphs = [Self.obsidianNote, Self.newFiles, Self.whoGetsThem, Self.memory]

            case let .webhook(notes, transcript):
                title = "This sends data about your meetings to \(draft.host ?? "the address above")"
                let events = HookPayload.Event.allCases.reversed().filter { draft.events.contains($0.rawValue) }.compactMap { event -> String? in
                    switch event {
                    case .notesFinished: Self.sentWithNotes
                    case .recordingFinished: Self.sentWithRecording
                    case .transcriptFinished: nil // No ready-made hook takes it.
                    }
                }
                let texts = switch (notes, transcript) {
                case (false, false): Self.noText
                case (true, false): Self.textOfNotes
                case (false, true): Self.textOfTranscript
                case (true, true): Self.bothTexts
                }
                paragraphs = events + [Self.leftEmpty, texts, Self.neverSent, Self.receiver, Self.memory]
            }
        }

        private static func folderTitle(_ folder: String) -> String {
            folder.isEmpty
                ? "This writes files into the folder you choose"
                : "This writes files into the folder \u{201C}\(BuiltInHookText.folderName(folder))\u{201D}"
        }

        // MARK: - Folders

        static let notesCopied =
            "When meeting notes are saved, it copies them into this folder. The transcript is not copied, but notes can hold all of it."
        static let notesAndTranscriptCopied = "When meeting notes are saved, it copies them into this folder, and the transcript if the app keeps one."
        static let copiedNames = "The files keep the names the app gave them, adjusted where the folder needs it. Such a name has the date and the title of "
            + "the meeting in it, or that of an imported file, which can name people."
        static let obsidianNote =
            "When meeting notes are saved, it copies them into this folder as a note named after the date and the title of the meeting, "
                + "which can name people. At the top it adds the title, the date and \u{201C}Meeting Transcriber\u{201D} as the source, unless they are there."
        static let newFiles = "It only makes new files. One that is there is never changed: one with the same content is not written again, "
            + "and if another has the name, the new file gets a number."
        static let newPairs = "It only makes new files. One that is there is never changed. Notes and transcript are not written again if both are there "
            + "with the same content. If another file has such a name, new files get a number."
        static let whoGetsThem =
            "The hook itself sends nothing over the network. But if the folder is on a server, or is synced, by iCloud Drive for example, "
                + "whoever runs that gets the files, with what was said and the names of people."

        // MARK: - Webhook

        static let sentWithNotes =
            "When meeting notes are saved: the title of the meeting, which can name people, when the recording began and ended, "
                + "the time of the event, and the app\u{2019}s numbers for the event, the job and the format."
        static let sentWithRecording =
            "When a recording is finished: the title of the meeting, which can name people, when the recording began and ended, "
                + "the time of the event, the name of the recorded app or microphone, whether the app transcribes it, "
                + "and the app\u{2019}s numbers for the event, the job and the format."
        static let leftEmpty = "What a meeting does not have is left empty, such as the title and the recording times of an imported file."
        static let noText = "The text of the notes and of the transcript is not sent with these settings."
        static let textOfNotes =
            "Also sent, as far as the app gives it to the hook for that meeting: the full text of the notes. "
                + "Notes can hold the whole transcript and the names of everybody who spoke. "
                + "The transcript file is not sent."
        static let textOfTranscript =
            "Also sent, as far as the app gives it to the hook for that meeting: the full transcript, "
                + "with everything that was said and the names of everybody who spoke. "
                + "The text of the notes is not sent."
        static let bothTexts =
            "Also sent, as far as the app gives them to the hook for that meeting: the full text of the notes and the full transcript, "
                + "with everything that was said and "
                + "the names of everybody who spoke."
        static let neverSent = "Audio and the places of files on this Mac are never sent. A secret, if you enter one, goes along every time."
        static let receiver =
            "Meeting Transcriber does not check who receives it. Redirects are not followed. While the server is busy or cannot be reached, "
                + "the hook tries again for up to ten minutes."

        static let memory =
            "To avoid doing the same twice, it keeps small marker files in ~/.local/state/meeting-transcriber-hooks. "
                + "They contain nothing about the meeting."
    }
#endif
