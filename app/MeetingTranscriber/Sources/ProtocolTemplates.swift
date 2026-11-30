// swiftlint:disable:this file_name - one file for the four template types (ID, name rules,
// store, migration), which change together; none of them is the file's single subject.
import Foundation
import os.log

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "ProtocolTemplates")

/// Which meeting-notes template a job or the default setting names: the
/// built-in prompt, or a Markdown file in the templates folder, by name.
///
/// Persisted as one string, `""` for the built-in and the name otherwise, in
/// `AppSettings` and in the pipeline snapshot alike. A string rather than the
/// synthesized enum encoding because every string decodes: a value this build
/// does not know becomes a name that falls back to the built-in with a warning,
/// where an unknown enum case would throw and drop the whole restored queue.
enum ProtocolTemplateID: Hashable, Codable {
    case builtIn
    case file(name: String)

    init(storedValue: String) {
        self = storedValue.isEmpty ? .builtIn : .file(name: storedValue)
    }

    var storedValue: String {
        switch self {
        case .builtIn: ""
        case let .file(name): name
        }
    }

    init(from decoder: any Decoder) throws {
        try self.init(storedValue: decoder.singleValueContainer().decode(String.self))
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(storedValue)
    }
}

/// The rules for naming a new template. The name becomes the file name, so it
/// must be one visible path component the store will list.
enum ProtocolTemplateName {
    static let maxLength = 80

    enum Refusal: LocalizedError, Equatable {
        case empty
        case tooLong
        case forbiddenCharacter
        case leadingDot
        case duplicate

        var errorDescription: String? {
            switch self {
            case .empty: "Enter a name for the template."
            case .tooLong: "Use at most \(ProtocolTemplateName.maxLength) characters."
            case .forbiddenCharacter: "A template name cannot contain “/” or “:”."
            case .leadingDot: "A template name cannot start with a dot."
            case .duplicate: "A template with this name already exists."
            }
        }
    }

    /// `raw` trimmed, when it can name a new template beside `existing`.
    static func validate(_ raw: String, existing: [String]) throws -> String {
        let name = stem(raw)
        if name.isEmpty { throw Refusal.empty }
        if name.count > maxLength { throw Refusal.tooLong }
        if name.contains("/") || name.contains(":") { throw Refusal.forbiddenCharacter }
        if name.hasPrefix(".") { throw Refusal.leadingDot }
        if isTaken(name, in: existing) { throw Refusal.duplicate }
        return name
    }

    /// `raw` trimmed and without a trailing ".md" in any case, which the
    /// store adds itself: typing "Board.md" names the file "Board.md".
    static func stem(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasSuffix(".md") else { return trimmed }
        return String(trimmed.dropLast(3)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Case-insensitive, because the default macOS volume treats `Board.md`
    /// and `board.md` as one file.
    static func isTaken(_ name: String, in existing: [String]) -> Bool {
        existing.contains { $0.caseInsensitiveCompare(name) == .orderedSame }
    }
}

/// The templates folder: every `*.md` file directly inside it is a template
/// named after the file. Every call reads the folder anew, so files added,
/// renamed or removed in Finder show up without a restart.
struct ProtocolTemplateStore {
    let directory: URL
    /// Reads a template file's text; a test passes one that records where it
    /// ran.
    private let readText: @Sendable (URL) -> String?

    init(directory: URL, readText: @escaping @Sendable (URL) -> String? = { try? String(contentsOf: $0, encoding: .utf8) }) {
        self.directory = directory
        self.readText = readText
    }

    static let production = Self(directory: AppPaths.protocolTemplatesDir)

    private static let fileExtension = "md"

    /// What a template resolves to when meeting notes are made.
    struct Resolution: Equatable {
        let text: String
        /// Set when the asked-for template could not be used and the built-in
        /// one stood in.
        let warning: String?
    }

    /// Template names, in Finder's order. Hidden files, other extensions and
    /// folders are not templates.
    func names() -> [String] {
        // A name once, also when a case-sensitive volume holds it in two
        // spellings of the extension ("Board.md" and "Board.MD"): they show
        // as one row, and which of the two files `fileURL(named:)` reaches,
        // for reading, opening and trashing, is unspecified (the listing's
        // order). Not handled further: Finder on the default volume cannot
        // make the pair.
        Array(Set(templateFiles().map { $0.deletingPathExtension().lastPathComponent }))
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// Where the template called `name` lives: its file as the folder spells
    /// it, or `<name>.md` for one that does not exist yet. The listing decides,
    /// not the path, so "Board.MD" is reached on a case-sensitive volume too.
    func fileURL(named name: String) -> URL {
        templateFiles().first { $0.deletingPathExtension().lastPathComponent == name }
            ?? directory.appendingPathComponent(name).appendingPathExtension(Self.fileExtension)
    }

    /// The template files directly in the folder: visible, `.md` in any case,
    /// and files rather than folders.
    private func templateFiles() -> [URL] {
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles,
        )) ?? []
        // Rebuilt on `directory`: the listing resolves links in the path
        // (/var to /private/var), and callers compare with `directory`.
        return entries
            .filter { $0.pathExtension.lowercased() == Self.fileExtension && Self.isFile($0) }
            .map { directory.appendingPathComponent($0.lastPathComponent) }
    }

    /// The built-in prompt, or the file's UTF-8 text. Nil for a file that is
    /// missing, unreadable or blank.
    func text(for id: ProtocolTemplateID) -> String? {
        guard case let .file(name) = id else { return ProtocolGenerator.protocolPrompt }
        guard let url = existingFile(named: name),
              let text = readText(url),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return text
    }

    /// `id`, or the built-in when it names a file that is not there: what the
    /// migration adopts. Jobs are stamped with the setting itself, so a run
    /// that falls back says so. The setting is left alone, so restoring the
    /// file restores the default.
    func effectiveDefault(_ id: ProtocolTemplateID) -> ProtocolTemplateID {
        if case let .file(name) = id, existingFile(named: name) == nil { return .builtIn }
        return id
    }

    /// The template's text, falling back to the built-in with a warning that
    /// names the template when its file is missing, unreadable or blank.
    func resolve(_ id: ProtocolTemplateID) -> Resolution {
        if let text = text(for: id) {
            return Resolution(text: text, warning: nil)
        }
        return Resolution(text: ProtocolGenerator.protocolPrompt, warning: Self.fallbackWarning(for: id))
    }

    /// The warning a job gets when `id` fell back to the built-in template.
    /// Matched by /v1 clients and persisted jobs; keep the text stable. It
    /// carries the template's name, so a client can match only the text
    /// around it.
    static func fallbackWarning(for id: ProtocolTemplateID) -> String {
        "Meeting notes template \"\(id.storedValue)\" was not found or is empty, so the built-in template was used"
    }

    /// The instructions a run sends for a template, and the warning to add to
    /// the job when the template fell back. The one place a job's choice
    /// becomes what the provider is asked.
    func instructions(for id: ProtocolTemplateID) -> (instructions: ProtocolInstructions, warning: String?) {
        let resolution = resolve(id)
        return (ProtocolInstructions(template: resolution.text), resolution.warning)
    }

    /// Creates a template under a name `ProtocolTemplateName.validate` accepts,
    /// holding the built-in text, and returns its file. Never overwrites a file
    /// that appeared since the folder was listed.
    @discardableResult
    func create(name raw: String) throws -> URL {
        let name = try ProtocolTemplateName.validate(raw, existing: names())
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = fileURL(named: name)
        try Data(ProtocolGenerator.protocolPrompt.utf8).write(to: url, options: .withoutOverwriting)
        return url
    }

    /// Moves a template's file to the Trash. `trashItem` is a parameter so a
    /// test never touches the real Trash.
    func trash(
        name: String,
        trashItem: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) },
    ) throws {
        guard let url = existingFile(named: name) else {
            throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: fileURL(named: name).path])
        }
        try trashItem(url)
    }

    /// The template's file, when `name` is one visible path component and a
    /// file (not a folder) is there. Names also come from the settings and the
    /// pipeline snapshot, so one that would leave the folder is never followed.
    private func existingFile(named name: String) -> URL? {
        guard !name.isEmpty, !name.contains("/"), !name.hasPrefix(".") else { return nil }
        let url = fileURL(named: name)
        return Self.isFile(url) ? url : nil
    }

    private static func isFile(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && !isDirectory.boolValue
    }
}

/// Carries the single custom prompt of earlier builds into the templates folder
/// and makes it the default template.
///
/// Completion is a marker file in the templates folder, never the folder's
/// existence, because Settings may create the folder first. The two steps run
/// separately because the dev and release builds share the folder but not
/// their UserDefaults: whichever build runs first copies the prompt, and each
/// build adopts the default the marker names once. The legacy file is never
/// modified or deleted, since an older build still reads it.
enum ProtocolTemplateMigration {
    /// Hidden, so the store never lists it. Holds the migrated template's name,
    /// empty when there was nothing to copy.
    static let markerFilename = ".legacy-prompt-migrated"

    static let templateName = "Custom Prompt"

    /// Runs on every launch, before `AppSettings` reads the default. Never
    /// throws: a failure is logged, leaves the default at the built-in for this
    /// launch, and the next launch tries again.
    static func run(defaults: UserDefaults, legacyPrompt: URL, store: ProtocolTemplateStore) {
        let marker = store.directory.appendingPathComponent(markerFilename)
        if !FileManager.default.fileExists(atPath: marker.path) {
            do {
                try copyLegacyPrompt(legacyPrompt, into: store, marker: marker)
            } catch {
                // No default is written here: an absent key reads as the
                // built-in now and still lets the retry make the copy the default.
                logger.error("protocol_template_migration_failed error=\(error.localizedDescription, privacy: .public)")
                return
            }
        }
        adoptDefault(marker: marker, defaults: defaults, legacyPrompt: legacyPrompt, store: store)
    }

    /// Step 1: copy a usable legacy prompt under the first free name, then
    /// write the marker. The marker comes last, so a failed copy leaves none.
    private static func copyLegacyPrompt(_ legacyPrompt: URL, into store: ProtocolTemplateStore, marker: URL) throws {
        try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
        let migratedName = try usablePrompt(at: legacyPrompt).map { try template(holding: $0, in: store) } ?? ""
        try Data(migratedName.utf8).write(to: marker, options: .atomic)
    }

    /// The template whose file holds exactly `prompt`: `preferred` when it
    /// does, else an earlier copy, else a new copy under the first free name.
    /// Reusing a copy that is already there keeps a launch whose marker write
    /// failed after the copy from adding "Custom Prompt 2" on the next one.
    /// Only names the migration gives count as copies: a template of the
    /// user's own with the same text stays theirs.
    private static func template(holding prompt: Data, in store: ProtocolTemplateStore, preferred: String? = nil) throws -> String {
        let holdsPrompt = { (name: String) in (try? Data(contentsOf: store.fileURL(named: name))) == prompt }
        if let preferred, holdsPrompt(preferred) { return preferred }
        if let existing = store.names().first(where: { isCopyName($0) && holdsPrompt($0) }) { return existing }
        let name = freeName(in: store)
        try prompt.write(to: store.fileURL(named: name), options: .atomic)
        logger.info("protocol_template_migrated")
        return name
    }

    /// The legacy prompt's bytes when the code before templates would have used
    /// them: the file exists, is UTF-8 and is not blank. A file that exists but
    /// cannot be read throws, so the next launch tries again.
    private static func usablePrompt(at url: URL) throws -> Data? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let data = try Data(contentsOf: url)
        guard let text = String(data: data, encoding: .utf8),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return data
    }

    /// Whether `name` is one `freeName` gives.
    private static func isCopyName(_ name: String) -> Bool {
        guard name != templateName else { return true }
        let prefix = templateName + " "
        return name.hasPrefix(prefix) && Int(name.dropFirst(prefix.count)).map { $0 > 1 } == true
    }

    /// "Custom Prompt", else "Custom Prompt 2", "Custom Prompt 3", …
    private static func freeName(in store: ProtocolTemplateStore) -> String {
        let existing = store.names()
        var number = 1
        while true {
            let candidate = number == 1 ? templateName : "\(templateName) \(number)"
            let path = store.fileURL(named: candidate).path
            if !ProtocolTemplateName.isTaken(candidate, in: existing), !FileManager.default.fileExists(atPath: path) {
                return candidate
            }
            number += 1
        }
    }

    /// Step 2: when this build has no default yet, take the template the
    /// marker names if its file is still there, else the built-in. One
    /// exception: an older build sharing the folder may have edited the legacy
    /// prompt since the copy was made. When the legacy prompt is newer than
    /// the copy and differs from it, the build takes a template holding the
    /// legacy prompt as it is now (a fresh copy under a free name if none
    /// does), so a usable prompt edited later is not replaced by the older
    /// copy. A Reset in the older build, which deletes or blanks the legacy
    /// prompt, is not followed: the copy is still adopted.
    /// A failure to read or copy the legacy prompt then writes no default, so
    /// the next launch tries again. A copy edited after the legacy prompt is
    /// the newer one and stays. A
    /// legacy prompt written after a marker that found nothing to copy is
    /// taken like an edited one, and so is one whose copy is gone (deleted or
    /// renamed in the build that made it, which keeps its own default): this
    /// build never chose anything and, as before templates, uses the prompt.
    private static func adoptDefault(
        marker: URL, defaults: UserDefaults, legacyPrompt: URL, store: ProtocolTemplateStore,
    ) {
        guard defaults.object(forKey: AppSettings.defaultProtocolTemplateKey) == nil else { return }
        guard let migratedName = try? String(contentsOf: marker, encoding: .utf8) else {
            logger.error("protocol_template_marker_unreadable")
            return
        }
        var name = migratedName.trimmingCharacters(in: .whitespacesAndNewlines)
        // A legacy prompt newer than the copy, or one whose copy is gone,
        // which an empty name (nothing was there to copy) counts as. A failure
        // to read it or to copy it writes no default, as a failed copy in
        // step 1 does, so the next launch tries again instead of settling this
        // build on the built-in template or an older copy for good.
        let copyGone = store.effectiveDefault(ProtocolTemplateID(storedValue: name)) == .builtIn
        if copyGone || legacyPromptIsNewer(legacyPrompt, than: store.fileURL(named: name)) {
            do {
                if let prompt = try usablePrompt(at: legacyPrompt) {
                    name = try template(holding: prompt, in: store, preferred: name.isEmpty ? nil : name)
                }
            } catch {
                logger.error("protocol_template_recopy_failed error=\(error.localizedDescription, privacy: .public)")
                return
            }
        }
        let template = store.effectiveDefault(ProtocolTemplateID(storedValue: name))
        defaults.set(template.storedValue, forKey: AppSettings.defaultProtocolTemplateKey)
    }

    /// Whether `legacy` was modified after `copy`; false when either is gone.
    private static func legacyPromptIsNewer(_ legacy: URL, than copy: URL) -> Bool {
        let modified = { (url: URL) in try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }
        guard let legacyDate = modified(legacy), let copyDate = modified(copy) else { return false }
        return legacyDate > copyDate
    }
}
