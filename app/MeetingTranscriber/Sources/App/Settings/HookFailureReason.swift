#if !APPSTORE
    import Automation
    import Core
    import Foundation

    /// Why a ready-made hook failed, short enough for the list: the last line of
    /// its script, and what the user can do in the cases that are known.
    ///
    /// Not for a program of the user's own. The API can show the list, and such a
    /// program may quote the notes.
    enum HookFailureReason {
        static let limit = 160

        static func text(_ run: HookRun, of kind: BuiltInHookKind, home: String = NSHomeDirectory()) -> String {
            guard case .exited = run.outcome, let line = ownLine(run.errorOutput, kind) else { return run.outcome.summary }
            return cleaned(line, home: home)
        }

        /// The last line, if the script itself wrote it: those begin with its name
        /// and by its rules hold nothing of a meeting. What a tool it calls
        /// complains about can name a file.
        private static func ownLine(_ output: String, _ kind: BuiltInHookKind) -> String? {
            let last = output.split(whereSeparator: \.isNewline).last { !$0.allSatisfy(\.isWhitespace) }
            let name = "\(kind.rawValue): "
            guard let last, last.hasPrefix(name) else { return nil }
            return String(last.dropFirst(name.count))
        }

        /// What the script adds for those who write its settings by hand.
        static let hintForFiles = " (a comment needs a line of its own)"

        static func cleaned(_ text: String, home: String = NSHomeDirectory()) -> String {
            let line = AppPaths.abbreviatingHome(in: oneLine(text), home: home).replacingOccurrences(of: hintForFiles, with: "")
            return line.count > limit ? line.prefix(limit - 1) + "\u{2026}" : line
        }

        /// Without control characters, and without the marks that turn the
        /// direction of writing.
        static func oneLine(_ text: String) -> String {
            String(String.UnicodeScalarView(text.unicodeScalars.map { scalar in
                switch scalar.properties.generalCategory {
                // The one that holds an emoji together.
                case .format where scalar == "\u{200D}": scalar
                case .control, .format, .lineSeparator, .paragraphSeparator: " "
                default: scalar
                }
            })).trimmingCharacters(in: .whitespaces)
        }

        /// With a capital and a full stop, unless it has an end already.
        static func sentence(_ text: String) -> String {
            let text = text.prefix(1).uppercased() + text.dropFirst()
            return text.last.map { ".?!\u{2026}".contains($0) } == true ? text : text + "."
        }

        // MARK: - Help

        /// A wording of the scripts, or of the app, and what helps then. The first
        /// that fits counts.
        static let help: [(wording: String, advice: String)] = [
            ("the server answered HTTP 401", "Check the secret under Edit, then run it again."),
            ("the server answered HTTP 403", "Check the secret under Edit, then run it again."),
            ("the server answered HTTP 404", "Check the address under Edit, then run it again."),
            ("the server answered HTTP 30", "The server sends to another address, which is not followed. Enter that one under Edit."),
            ("not delivered", "The server was busy or could not be reached. Run it again later."),
            ("a folder that is not there", "If it is on another disk, connect the disk. Otherwise choose the folder again under Edit."),
            ("it is on a network volume", "Choose a folder on this Mac under Edit."),
            ("cannot write into the folder", "Choose another folder under Edit if you cannot write there yourself."),
            ("the Keychain did not give the address", "Enter the address again under Edit, and choose Allow if macOS asks."),
        ]

        static func advice(for reason: String) -> String? {
            help.first { reason.contains($0.wording) }?.advice
        }
    }
#endif
