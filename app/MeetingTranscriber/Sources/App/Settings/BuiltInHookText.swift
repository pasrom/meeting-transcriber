#if !APPSTORE
    import Automation
    import Core
    import Foundation

    /// The words for the ready-made hooks in Settings.
    enum BuiltInHookText {
        static let emptyList =
            "No hooks yet. A hook passes finished transcripts, notes or recordings on: into a folder, "
                + "into Obsidian, to a web address, or to a program of yours."

        static func title(_ kind: BuiltInHookKind) -> String {
            switch kind {
            case .copyNotes: "Copy Notes to a Folder"
            case .obsidian: "Obsidian"
            case .webhook: "Webhook"
            }
        }

        /// Below the title of the form.
        static func purpose(_ kind: BuiltInHookKind) -> String {
            switch kind {
            case .copyNotes: "Copies the notes of every meeting into a folder of yours."
            case .obsidian: "Puts the notes of every meeting into a folder of your Obsidian vault."
            case .webhook: "Sends data about a finished meeting to a web address of yours, as an HTTP POST with JSON."
            }
        }

        /// The line below a hook in the list. The API can show that window, so it
        /// names the folder and neither its path nor an address.
        static func row(_ hook: BuiltInHook) -> String {
            var parts: [String] = []
            if let folder = hook.settings.folder { parts.append("Folder \u{201C}\(folderName(folder))\u{201D}") }
            switch hook.settings {
            case let .copyNotes(_, transcript): parts.append(transcript ? "notes and transcript" : "notes only")
            case .obsidian: break
            case .webhook(true, true): parts.append("Title, times, text of notes and transcript")
            case .webhook(true, false): parts.append("Title, times and text of the notes")
            case .webhook(false, true): parts.append("Title, times and text of the transcript")
            case .webhook(false, false): parts.append("Title and times, no text")
            }
            let events = HookPayload.Event.allCases.filter { hook.events.contains($0.rawValue) }.compactMap { event -> String? in
                switch event {
                case .recordingFinished: "when a recording is finished"
                case .transcriptFinished: nil // No ready-made hook takes it.
                case .notesFinished: "when meeting notes are saved"
                }
            }
            return (parts + [events.joined(separator: " and ")]).joined(separator: " \u{B7} ")
        }

        /// What VoiceOver calls the hook, so that its buttons are told from those of
        /// the next one. The folder without its path, as in the row.
        static func spokenName(_ hook: BuiltInHook) -> String {
            [title(hook.settings.kind), hook.settings.folder.map(folderName)].compactMap(\.self).joined(separator: ", ")
        }

        /// On one line, whatever somebody has called the folder.
        static func folderName(_ path: String) -> String {
            HookFailureReason.oneLine(HookPath.name(of: path))
        }

        /// Why nothing was saved, or cannot be yet.
        static func problem(_ problem: BuiltInHookProblem) -> String {
            switch problem {
            case .folder:
                "A hook cannot use a path that ends with a space, has a line break or a tab in it, or \u{201C}.\u{201D} "
                    + "or \u{201C}..\u{201D} as a folder, or is longer than 4096 bytes. Choose another folder."

            case .address:
                "The address has to start with https://, or with http:// for this Mac (localhost). It must not hold a user name, spaces, quotation marks "
                    + "or backslashes, and not be longer than 4096 bytes."

            case .secret:
                "The secret has to be one line of at most 4096 bytes, without quotation marks around it."

            case .events:
                "Turn on at least one event."

            case .sameFolder:
                "Not saved: a hook of this kind writes into this folder already."

            case .keychain:
                "Not saved: the Keychain did not take the address and the secret. Try again, and choose Allow if macOS asks."

            case .gone:
                "Not saved: the hook was removed in the meantime."
            }
        }

        /// For a form whose hook was changed behind it.
        static let outdated = "This hook has been changed or removed since you opened this form. Cancel, then look at it again."

        // MARK: - The test

        /// A test for a folder sends nothing, so its button does not say so.
        static func testButton(_ kind: BuiltInHookKind) -> String {
            switch kind {
            case .copyNotes, .obsidian: "Write a Test File"
            case .webhook: "Send a Test"
            }
        }

        /// What the test does, to be read before it is tried.
        static func test(_ kind: BuiltInHookKind, withSecret: Bool) -> String {
            switch kind {
            case .copyNotes, .obsidian:
                "Writes a small file named \u{201C}Meeting Transcriber test\u{201D}, with date and time, into this folder."

            case .webhook:
                "Sends a made-up meeting, marked as a test, to this address\(withSecret ? ", with your secret" : "")."
            }
        }

        static func result(_ result: BuiltInHookTest.Result, _ kind: BuiltInHookKind) -> String {
            switch result {
            case let .worked(seconds):
                kind == .webhook
                    ? "Delivered: the server accepted it, after \(seconds.formatted(.number.precision(.fractionLength(1)))) s."
                    : "The test file was written. You can delete it."

            case let .failed(reason):
                HookFailureReason.sentence(HookFailureReason.cleaned(reason))

            case let .invalid(problem):
                Self.problem(problem)
            }
        }

        // MARK: - Notes in the form

        static func note(_ finding: HookFolderFinding) -> String {
            switch finding {
            case .missing:
                "There is no folder at this place. If it is on another disk, connect the disk first."

            case .notWritable:
                "You cannot write to this folder. Choose another one."

            case .networkVolume:
                "This folder is on a network volume, where macOS did not let a hook create files when we tried it. Choose a folder on this Mac."

            case .iCloudDrive:
                "This folder is in iCloud Drive, which we have not tried. Write a test file to see whether it works."

            case .doesNotAnswer:
                "The disk of this folder does not answer at the moment."

            case .unknown:
                "The app cannot look at this folder. Write a test file to see whether the hook can write there."
            }
        }

        static func sharesFolder(with other: BuiltInHookKind) -> String {
            "\u{201C}\(title(other))\u{201D} writes into this folder too, so the notes of every meeting will be there twice."
        }

        /// For a script the user added by hand. Only its name is known.
        static func alsoAdded(_ kind: BuiltInHookKind) -> String {
            "You have a hook of your own that is also called \u{201C}\(scriptName(kind))\u{201D}. If it is the same script, both will run: remove one of them."
        }

        static func scriptName(_ kind: BuiltInHookKind) -> String {
            "\(kind.rawValue).sh"
        }
    }
#endif
