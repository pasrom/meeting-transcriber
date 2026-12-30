#if !APPSTORE
    import Automation
    import Core
    import Foundation

    /// What the form of a ready-made hook has in its fields, saved or not.
    struct BuiltInHookDraft: Equatable {
        let kind: BuiltInHookKind
        var folder = ""
        var includesNotes = false
        var includesTranscript = false
        var destination = HookDestination(url: "")
        var events: Set = [HookPayload.Event.notesFinished.rawValue]

        init(_ kind: BuiltInHookKind) {
            self.kind = kind
        }

        /// As the hook is stored, without address and secret.
        init(_ hook: BuiltInHook) {
            kind = hook.settings.kind
            events = hook.events
            switch hook.settings {
            case let .copyNotes(folder, transcript): (self.folder, includesTranscript) = (folder, transcript)
            case let .obsidian(folder): self.folder = folder
            case let .webhook(notes, transcript): (includesNotes, includesTranscript) = (notes, transcript)
            }
        }

        /// Only with the notes there are texts to send, so without that event
        /// the switches for them count as off.
        var hasTexts: Bool {
            events.contains(HookPayload.Event.notesFinished.rawValue)
        }

        var settings: BuiltInHookSettings {
            switch kind {
            case .copyNotes: .copyNotes(folder: folder, transcript: includesTranscript)
            case .obsidian: .obsidian(folder: folder)
            case .webhook: .webhook(notes: includesNotes && hasTexts, transcript: includesTranscript && hasTexts)
            }
        }

        /// Without the space around them that comes along when they are pasted,
        /// which the script would refuse. Nil for a hook that sends nothing.
        var target: HookDestination? {
            guard kind == .webhook else { return nil }
            func trimmed(_ text: String) -> String {
                text.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return HookDestination(url: trimmed(destination.url), secret: destination.secret.map(trimmed))
        }

        /// Server and port alone, for the heading. Nil while there is no address
        /// the hook would take.
        var host: String? {
            guard let target, target.problem != .address, let start = target.url.range(of: "://")?.upperBound else { return nil }
            return String(target.url[start...].prefix { !"/?#".contains($0) })
        }

        /// What keeps a test from being tried. It does not need an event.
        var testProblem: BuiltInHookProblem? {
            settings.problem ?? target?.problem
        }

        var problem: BuiltInHookProblem? {
            testProblem ?? (events.isEmpty ? .events : nil)
        }

        /// By bytes: a yes holds only for exactly the folder that was shown. Whether
        /// two hooks write into one folder is told in another way, on purpose
        /// (`BuiltInHookSettings.isInSameFolder`).
        func hasSameFolder(as other: Self) -> Bool {
            BuiltInHookSettings.obsidian(folder: folder) == .obsidian(folder: other.folder)
        }

        /// Whether it sends or writes something that did not go out with
        /// `agreed`, or to somewhere else. A new secret for the same address does
        /// not count.
        func goesBeyond(_ agreed: Self) -> Bool {
            guard hasSameFolder(as: agreed) else { return true }
            guard target.map({ HookDestination(url: $0.url) }) == agreed.target.map({ HookDestination(url: $0.url) }) else { return true }
            return !events.isSubset(of: agreed.events) || !settings.texts.isSubset(of: agreed.settings.texts)
        }
    }

    private extension BuiltInHookSettings {
        /// The texts that go out, which are the files its script opens.
        var texts: Set<String> {
            neededCopies
        }
    }
#endif
