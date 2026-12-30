#if !APPSTORE
    import Automation
    import Core
    import Foundation

    /// The words for the ready-made hooks in Settings.
    enum BuiltInHookText {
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
            let events = HookPayload.Event.allCases.filter { hook.events.contains($0.rawValue) }.map { event in
                switch event {
                case .recordingFinished: "when a recording is finished"
                case .notesFinished: "when meeting notes are saved"
                }
            }
            return (parts + [events.joined(separator: " and ")]).joined(separator: " \u{B7} ")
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

        static func scriptName(_ kind: BuiltInHookKind) -> String {
            "\(kind.rawValue).sh"
        }
    }
#endif
