import AppKit

/// A Homebrew cask this app can have been installed from.
struct HomebrewCask: Equatable {
    static let ownTap = "pasrom/meeting-transcriber"
    static let stable = Self(token: "meeting-transcriber", tap: ownTap)
    static let beta = Self(token: "meeting-transcriber@beta", tap: ownTap)
    /// In Homebrew's own cask repository.
    static let official = Self(token: "meetingtranscriber", tap: "homebrew/cask")

    let token: String
    /// Where the cask comes from, as Homebrew records it (`owner/name`).
    let tap: String

    /// `brew update` first: the release this app saw is published before the
    /// tap is bumped, and brew's own auto-update may be off or not yet due,
    /// either of which makes a bare upgrade answer "already up to date". For our
    /// own tap the token is qualified, which keeps a same-named cask elsewhere
    /// from being picked. Any other cask goes by its bare token, which Homebrew
    /// resolves. The official repository is updated separately from our release,
    /// so there the command can answer "already up to date" until it has caught
    /// up.
    var upgradeCommand: String {
        "brew update && brew upgrade --cask \(tap == Self.ownTap ? "\(tap)/\(token)" : token)"
    }
}

/// How an available update should reach this install.
///
/// The update prompt used to open the release DMG for everyone. For a Homebrew
/// install that is the wrong path: dragging the new app over the cask-installed
/// copy leaves Homebrew's record at the old version, so `brew outdated` and
/// `brew upgrade` stop reflecting what is installed. When the app came from a
/// cask that also carries the release, the prompt hands out the brew command
/// instead, which updates the app and the record together.
enum UpdateInstallRoute: Equatable {
    /// Upgrade through the installed cask.
    case homebrew(command: String)
    /// Download the release DMG, or open the release page when it has none
    /// (see `resolve` for the links it accepts).
    case download(URL)

    /// Apple Silicon and Intel Homebrew prefixes.
    static let caskroomRoots = ["/opt/homebrew/Caskroom", "/usr/local/Caskroom"]

    /// Where every cask's `app` stanza puts the bundle.
    static let caskAppPath = "/Applications/MeetingTranscriber.app"

    /// The cask this app was installed from, or `nil` for a DMG install.
    ///
    /// Judged by the cask's Caskroom directory, which Homebrew keeps for as long
    /// as the cask is installed, and by the running bundle sitting where the
    /// cask puts it. The Caskroom is machine-wide, so without the path check a
    /// development build or a second copy elsewhere would be told to upgrade
    /// the cask, which leaves the copy actually running untouched.
    ///
    /// The tap comes from the receipt Homebrew writes into that directory, not
    /// from the token: a cask in the official repository may carry the same
    /// token as ours. Without a readable receipt the tap we know for the token
    /// is assumed. All casks install to the same path, so at most one directory
    /// is expected; with several, the last one installed put the running app
    /// there.
    static func installedCask(
        bundlePath: String = Bundle.main.bundleURL.resolvingSymlinksInPath().path,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) },
        contents: (String) -> Data? = { FileManager.default.contents(atPath: $0) },
    ) -> HomebrewCask? {
        guard bundlePath == caskAppPath else { return nil }
        var newest: (cask: HomebrewCask, time: Double)?
        for root in caskroomRoots {
            for known in [HomebrewCask.stable, .beta, .official] where fileExists("\(root)/\(known.token)") {
                let receipt = contents("\(root)/\(known.token)/.metadata/INSTALL_RECEIPT.json")
                    .flatMap { try? JSONDecoder().decode(CaskReceipt.self, from: $0) }
                let time = receipt?.time ?? 0
                if let newest, newest.time >= time { continue }
                newest = (HomebrewCask(token: known.token, tap: receipt?.source?.tap ?? known.tap), time)
            }
        }
        return newest?.cask
    }

    /// The parts read from Homebrew's `INSTALL_RECEIPT.json`.
    private struct CaskReceipt: Decodable {
        struct Source: Decodable {
            let tap: String?
        }

        let source: Source?
        /// Of the last install or upgrade, in seconds since 1970.
        let time: Double?
    }

    /// The route for `update` given the cask this app was installed from.
    ///
    /// The beta cask is never behind stable: a stable release carries it
    /// forward unless beta is already ahead, so a brew upgrade delivers the
    /// offered release or a newer one. The other casks never carry a
    /// pre-release: for one, a brew command would report "already up to date",
    /// so the DMG is the only way to get it.
    static func resolve(update: ReleaseInfo, installedCask: HomebrewCask?) -> Self {
        if let installedCask, installedCask == .beta || !update.prerelease {
            return .homebrew(command: installedCask.upgradeCommand)
        }
        let candidates = [update.dmgURL, update.htmlURL].compactMap(\.self)
        return .download(candidates.first(where: isTrustedReleaseURL) ?? releasesPage)
    }

    /// The repository's releases page, opened when the release offers no link
    /// that passes `isTrustedReleaseURL`.
    static let releasesPage = URL(
        string: "https://github.com/\(GitHubReleaseProvider.owner)/\(GitHubReleaseProvider.repo)/releases",
    )! // swiftlint:disable:this force_unwrapping

    /// Whether a link from the release JSON may be handed to the workspace:
    /// `https` on exactly `github.com`, with no userinfo and no explicit port.
    ///
    /// The JSON decides what gets opened, and `NSWorkspace.open` launches
    /// whatever handler the scheme maps to, so a `file:` or custom-scheme link
    /// would run local code rather than show a page. Both the release page and
    /// the DMG asset (`/releases/download/...`) live on `github.com`; the
    /// redirect to the asset CDN happens in the browser, so no other host is
    /// needed. Userinfo is refused so `https://github.com@evil.example/` cannot
    /// read as GitHub.
    static func isTrustedReleaseURL(_ url: URL) -> Bool {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        return parts.scheme?.lowercased() == "https"
            && parts.host?.lowercased() == "github.com"
            && parts.user == nil && parts.password == nil
            && parts.port == nil
    }

    /// Carry out the route: copy the brew command, or open the download.
    @MainActor
    func perform(pasteboard: NSPasteboard = .general, workspace: NSWorkspace = .shared) {
        switch self {
        case let .homebrew(command):
            pasteboard.clearContents()
            pasteboard.setString(command, forType: .string)

        case let .download(url):
            workspace.open(url)
        }
    }
}
