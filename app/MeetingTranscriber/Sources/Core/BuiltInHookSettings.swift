#if !APPSTORE
    import Foundation

    /// The hooks that come with the app, by the name their script and its folder have.
    package enum BuiltInHookKind: String, CaseIterable, Sendable {
        case copyNotes = "copy-notes"
        case obsidian
        case webhook

        /// What the script does something for; it ignores any other event.
        package var events: Set<String> {
            switch self {
            case .copyNotes, .obsidian: ["notes.finished"]
            case .webhook: ["notes.finished", "recording.finished"]
            }
        }

        /// The number of the text the user agrees to. It goes up with every
        /// change of what the hook sends, or where it writes.
        package var consent: Int {
            switch self {
            case .copyNotes, .obsidian, .webhook: 1
            }
        }
    }

    /// What a ready-made hook is set to, without anything secret. The names and
    /// values are those its script reads, in the stored list as well.
    package enum BuiltInHookSettings: Equatable, Sendable {
        case copyNotes(folder: String, transcript: Bool)
        case obsidian(folder: String)
        case webhook(notes: Bool, transcript: Bool)

        package var kind: BuiltInHookKind {
            switch self {
            case .copyNotes: .copyNotes
            case .obsidian: .obsidian
            case .webhook: .webhook
            }
        }

        /// Where the hook writes; nil for one that writes into no folder.
        package var folder: String? {
            switch self {
            case let .copyNotes(folder, _), let .obsidian(folder): folder
            case .webhook: nil
            }
        }

        /// The files of an event the script opens, by the name their copies
        /// have. Never a recording.
        package var neededCopies: Set<String> {
            switch self {
            case let .copyNotes(_, transcript): transcript ? ["notes", "transcript"] : ["notes"]
            case .obsidian: ["notes"]
            case let .webhook(notes, transcript): Set((notes ? ["notes"] : []) + (transcript ? ["transcript"] : []))
            }
        }

        /// Whether both write into one folder. On purpose as `String` compares
        /// them, and not by bytes as in `==`: the usual volume of a Mac takes
        /// both spellings of an accent for one folder, and to miss that would let
        /// two hooks write there. The price is a refusal on the rare volume that
        /// has both. Upper and lower case count as different, and a link as a
        /// folder of its own: only the disk knows better, and asking one that
        /// does not answer would hold up the app.
        package func isInSameFolder(as other: Self) -> Bool {
            guard let folder, let otherFolder = other.folder else { return false }
            return Self.parts(of: folder) == Self.parts(of: otherFolder)
        }

        /// Its parts, without looking at the disk.
        private static func parts(of folder: String) -> [Substring] {
            folder.split(separator: "/").reduce(into: []) { parts, part in
                if part == ".." { _ = parts.popLast() } else if part != "." { parts.append(part) }
            }
        }

        var values: [String: String] {
            func word(_ value: Bool) -> String {
                value ? "yes" : "no"
            }
            return switch self {
            case let .copyNotes(folder, transcript): ["folder": folder, "transcript": word(transcript)]
            case let .obsidian(folder): ["folder": folder]
            case let .webhook(notes, transcript): ["notes": word(notes), "transcript": word(transcript)]
            }
        }

        /// By bytes, as with `HookDestination`.
        package static func == (one: Self, other: Self) -> Bool {
            one.kind == other.kind && one.values.allSatisfy { name, value in
                other.values[name].map { HookSettingValue.isSame($0, value) } ?? false
            }
        }

        /// Nil unless the values are what this version would have written: a
        /// name it does not know could change what the hook does.
        init?(_ kind: BuiltInHookKind, _ values: [String: String]) {
            let folder = values["folder"] ?? ""
            self = switch kind {
            case .copyNotes: .copyNotes(folder: folder, transcript: values["transcript"] == "yes")
            case .obsidian: .obsidian(folder: folder)
            case .webhook: .webhook(notes: values["notes"] == "yes", transcript: values["transcript"] == "yes")
            }
            guard self.values == values, problem == nil else { return nil }
        }

        /// Why the script would refuse them.
        package var problem: BuiltInHookProblem? {
            guard let folder else { return nil }
            return folder.hasPrefix("/") && HookSettingValue.isPassable(folder) ? nil : .folder
        }
    }

    /// Why a ready-made hook is not saved, or not tried.
    package enum BuiltInHookProblem: Error, Equatable, Sendable {
        /// Not an absolute path, or one that cannot be handed to the script.
        case folder
        /// The script takes https, and http to this Mac only.
        case address
        case secret
        /// None, or one the hook does nothing for.
        case events
        /// A hook of this kind writes into that folder already.
        case sameFolder
        /// The Keychain did not take the address.
        case keychain
        /// It is no longer on the list, or was changed while the Keychain was
        /// asked.
        case gone
    }

    enum HookSettingValue {
        /// In bytes. Two of them and the other settings fit into the pipe they
        /// are handed over in; a path is never as long.
        static let limit = 4096

        /// Whether they are the same bytes. To `String`, a letter with an accent
        /// is the same as the letter followed by the accent; to a server it is
        /// another address or secret.
        static func isSame(_ one: String?, _ other: String?) -> Bool {
            one.map { Array($0.utf8) } == other.map { Array($0.utf8) }
        }

        /// Whether the script gets the value as it is. It reads one setting per
        /// line, cuts the space around a value and refuses quotes around it.
        static func isPassable(_ value: String) -> Bool {
            guard !value.isEmpty, value.utf8.count <= limit, value == value.trimmingCharacters(in: .whitespacesAndNewlines),
                  !value.unicodeScalars.contains(where: { $0.properties.generalCategory == .control })
            else { return false }
            let bytes = value.utf8
            return bytes.count < 2 || bytes.first != bytes.last || !"\"'".utf8.contains(bytes[bytes.startIndex])
        }
    }

    /// Where a webhook sends to. The address alone can be what lets somebody in,
    /// so both are kept in the Keychain only, in one entry.
    ///
    /// The secret belongs to the address: whoever changes the address has to
    /// give it again, so that it is not sent somewhere else by mistake.
    package struct HookDestination: Codable, Equatable, Sendable, CustomStringConvertible, CustomReflectable {
        package var url: String {
            didSet { if !HookSettingValue.isSame(url, oldValue) { secret = nil } }
        }

        /// Nil for none, which an empty one becomes.
        package var secret: String? {
            didSet { if secret?.isEmpty == true { secret = nil } }
        }

        package init(url: String, secret: String? = nil) {
            self.url = url
            self.secret = secret?.isEmpty == true ? nil : secret
        }

        package static func == (one: Self, other: Self) -> Bool {
            HookSettingValue.isSame(one.url, other.url) && HookSettingValue.isSame(one.secret, other.secret)
        }

        /// Neither gets into a log or an error by being printed.
        package var description: String {
            "HookDestination"
        }

        package var customMirror: Mirror {
            Mirror(self, children: [])
        }

        /// Why the script would refuse it, by the rules of `webhook.sh`.
        package var problem: BuiltInHookProblem? {
            guard Self.isAccepted(url) else { return .address }
            return secret.map(HookSettingValue.isPassable) == false ? .secret : nil
        }

        /// Over bytes, as the script sees them: to `Character`, a sign with an
        /// accent on it is another sign.
        private static func isAccepted(_ url: String) -> Bool {
            guard HookSettingValue.isPassable(url),
                  !url.unicodeScalars.contains(where: { $0.properties.isWhitespace || $0 == "\"" || $0 == "\\" })
            else { return false }
            let bytes = Array(url.utf8)
            let isEncrypted = bytes.starts(with: "https://".utf8)
            guard isEncrypted || bytes.starts(with: "http://".utf8) else { return false }
            let host = bytes.dropFirst(isEncrypted ? 8 : 7).prefix { !"/?#".utf8.contains($0) }
            guard !host.isEmpty, !host.contains(UInt8(ascii: "@")) else { return false }
            return isEncrypted || ["localhost", "127.0.0.1", "[::1]"].contains { name in
                guard host.starts(with: name.utf8) else { return false }
                let port = host.dropFirst(name.utf8.count)
                return port.isEmpty || port.first == UInt8(ascii: ":") && port.dropFirst().allSatisfy { "0123456789".utf8.contains($0) }
            }
        }
    }
#endif
