import AppKit
@testable import MeetingTranscriber
import XCTest

@MainActor
final class UpdateInstallRouteTests: XCTestCase {
    private static let dmgLink = "https://github.com/pasrom/meeting-transcriber/releases/download/v1.0.0/app.dmg"
    private static let releasesPage = "https://github.com/pasrom/meeting-transcriber/releases"

    private func release(prerelease: Bool = false, dmg: Bool = true) throws -> ReleaseInfo {
        try ReleaseInfo(
            tagName: prerelease ? "v1.0.0-rc1" : "v1.0.0",
            name: "Release",
            prerelease: prerelease,
            htmlURL: XCTUnwrap(URL(string: "https://github.com/pasrom/meeting-transcriber/releases/tag/v1.0.0")),
            dmgURL: dmg ? URL(string: Self.dmgLink) : nil,
        )
    }

    private let caskApp = UpdateInstallRoute.caskAppPath

    // MARK: - installedCask

    /// Looks the cask up in a made-up Caskroom: each key is a cask directory,
    /// each value the receipt inside it, nil for none.
    private func installedCask(_ caskroom: [String: String?], bundlePath: String? = nil) -> HomebrewCask? {
        UpdateInstallRoute.installedCask(
            bundlePath: bundlePath ?? caskApp,
            fileExists: { caskroom[$0] != nil },
            contents: { path in
                let suffix = "/.metadata/INSTALL_RECEIPT.json"
                guard path.hasSuffix(suffix), let receipt = caskroom[String(path.dropLast(suffix.count))] else { return nil }
                return receipt.map { Data($0.utf8) }
            },
        )
    }

    /// The fields of a receipt this app reads, among some it does not.
    private func receipt(tap: String, time: Int = 1_797_880_645) -> String {
        #"{"homebrew_version":"7.0.21","time":\#(time),"source":{"tap":"\#(tap)","version":"0.11.0"},"arch":"arm64"}"#
    }

    func testInstalledCaskFindsStableUnderAppleSiliconPrefix() {
        XCTAssertEqual(
            installedCask(["/opt/homebrew/Caskroom/meeting-transcriber": receipt(tap: "pasrom/meeting-transcriber")]),
            .stable,
        )
    }

    func testInstalledCaskFindsBetaUnderIntelPrefix() {
        XCTAssertEqual(
            installedCask(["/usr/local/Caskroom/meeting-transcriber@beta": receipt(tap: "pasrom/meeting-transcriber")]),
            .beta,
        )
    }

    func testInstalledCaskFindsTheOfficialCask() {
        XCTAssertEqual(
            installedCask(["/opt/homebrew/Caskroom/meetingtranscriber": receipt(tap: "homebrew/cask")]),
            .official,
        )
    }

    /// The official cask may end up with our token; only the receipt tells them
    /// apart.
    func testInstalledCaskTakesTheTapFromTheReceipt() {
        let cask = installedCask(["/opt/homebrew/Caskroom/meeting-transcriber": receipt(tap: "homebrew/cask")])
        XCTAssertEqual(cask, HomebrewCask(token: "meeting-transcriber", tap: "homebrew/cask"))
    }

    /// No receipt, one that is not JSON, and one without a tap.
    func testInstalledCaskWithoutAUsableReceiptAssumesTheKnownTap() {
        for unusable in [nil, "not json", #"{"source":{"tap":null}}"#, "{}"] {
            for known in [HomebrewCask.stable, .beta, .official] {
                XCTAssertEqual(
                    installedCask(["/opt/homebrew/Caskroom/\(known.token)": unusable]), known,
                    unusable ?? "no receipt",
                )
            }
        }
    }

    /// Both directories can be left after a change from one cask to the other.
    /// The later install put the running app in place, whichever it was.
    func testInstalledCaskWithTwoDirectoriesIsTheLaterInstall() {
        for (tapTime, officialTime, expected) in [(100, 200, HomebrewCask.official), (200, 100, .stable)] {
            XCTAssertEqual(
                installedCask([
                    "/opt/homebrew/Caskroom/meeting-transcriber": receipt(tap: "pasrom/meeting-transcriber", time: tapTime),
                    "/opt/homebrew/Caskroom/meetingtranscriber": receipt(tap: "homebrew/cask", time: officialTime),
                ]),
                expected,
            )
        }
    }

    /// A directory with a receipt outranks one without; with none at all, our
    /// own cask is taken first.
    func testInstalledCaskWithTwoDirectoriesAndMissingReceipts() {
        let stable = "/opt/homebrew/Caskroom/meeting-transcriber", official = "/opt/homebrew/Caskroom/meetingtranscriber"
        XCTAssertEqual(installedCask([stable: nil, official: receipt(tap: "homebrew/cask")]), .official)
        XCTAssertEqual(installedCask([stable: nil, official: nil]), .stable)
    }

    func testInstalledCaskIsNilWithoutCaskroomEntry() {
        XCTAssertNil(installedCask([:]))
    }

    /// The Caskroom is machine-wide: a dev build or a second copy on a Mac
    /// that has the cask must not be told to upgrade a different app.
    func testInstalledCaskIsNilWhenRunningBundleIsNotTheCaskApp() {
        XCTAssertNil(installedCask(
            ["/opt/homebrew/Caskroom/meeting-transcriber": receipt(tap: "pasrom/meeting-transcriber")],
            bundlePath: "/Users/dev/.build/MeetingTranscriber-Dev.app",
        ))
    }

    // MARK: - resolve

    func testStableCaskGetsBrewCommandForStableRelease() throws {
        let route = try UpdateInstallRoute.resolve(update: release(), installedCask: .stable)
        XCTAssertEqual(
            route,
            .homebrew(command: "brew update && brew upgrade --cask pasrom/meeting-transcriber/meeting-transcriber"),
        )
    }

    /// The stable cask never carries a pre-release, so brew would report it as
    /// up to date; the DMG is the only way to the release.
    func testStableCaskFallsBackToDownloadForPrerelease() throws {
        let route = try UpdateInstallRoute.resolve(
            update: release(prerelease: true), installedCask: .stable,
        )
        try XCTAssertEqual(route, .download(XCTUnwrap(URL(string: Self.dmgLink))))
    }

    /// Not in our tap, so the tap-qualified name would not be found.
    func testOfficialCaskGetsBrewCommandWithoutOurTap() throws {
        let route = try UpdateInstallRoute.resolve(update: release(), installedCask: .official)
        XCTAssertEqual(route, .homebrew(command: "brew update && brew upgrade --cask meetingtranscriber"))
    }

    /// Under our token too, the tap decides.
    func testOfficialCaskWithOurTokenGetsTheBareToken() throws {
        let cask = HomebrewCask(token: "meeting-transcriber", tap: "homebrew/cask")
        let route = try UpdateInstallRoute.resolve(update: release(), installedCask: cask)
        XCTAssertEqual(route, .homebrew(command: "brew update && brew upgrade --cask meeting-transcriber"))
    }

    func testOfficialCaskFallsBackToDownloadForPrerelease() throws {
        let route = try UpdateInstallRoute.resolve(
            update: release(prerelease: true), installedCask: .official,
        )
        try XCTAssertEqual(route, .download(XCTUnwrap(URL(string: Self.dmgLink))))
    }

    /// The beta cask is carried forward on stable releases too.
    func testBetaCaskGetsBrewCommandForStableAndPrerelease() throws {
        for prerelease in [false, true] {
            let route = try UpdateInstallRoute.resolve(
                update: release(prerelease: prerelease), installedCask: .beta,
            )
            XCTAssertEqual(route, .homebrew(command: "brew update && brew upgrade --cask pasrom/meeting-transcriber/meeting-transcriber@beta"))
        }
    }

    func testDMGInstallGetsDownload() throws {
        let route = try UpdateInstallRoute.resolve(update: release(), installedCask: nil)
        try XCTAssertEqual(route, .download(XCTUnwrap(URL(string: Self.dmgLink))))
    }

    func testDownloadFallsBackToReleasePageWithoutDMG() throws {
        let update = try release(dmg: false)
        let route = UpdateInstallRoute.resolve(update: update, installedCask: nil)
        XCTAssertEqual(route, .download(update.htmlURL))
    }

    /// The release JSON decides what gets opened, so a link that is not an
    /// https github.com URL must never reach the workspace.
    func testUntrustedDMGLinkFallsBackToReleasePage() throws {
        let update = try ReleaseInfo(
            tagName: "v1.0.0", name: "Release", prerelease: false,
            htmlURL: XCTUnwrap(URL(string: "https://github.com/pasrom/meeting-transcriber/releases/tag/v1.0.0")),
            dmgURL: URL(string: "https://evil.example/app.dmg"),
        )
        let route = UpdateInstallRoute.resolve(update: update, installedCask: nil)
        XCTAssertEqual(route, .download(update.htmlURL))
    }

    func testUntrustedLinksFallBackToRepositoryReleases() throws {
        let update = try ReleaseInfo(
            tagName: "v1.0.0", name: "Release", prerelease: false,
            htmlURL: XCTUnwrap(URL(string: "file:///Applications/Calculator.app")),
            dmgURL: URL(string: "http://github.com/pasrom/meeting-transcriber/releases/download/v1.0.0/app.dmg"),
        )
        let route = UpdateInstallRoute.resolve(update: update, installedCask: nil)
        try XCTAssertEqual(route, .download(XCTUnwrap(URL(string: Self.releasesPage))))
    }

    // MARK: - isTrustedReleaseURL

    func testTrustedReleaseURLAcceptsGitHubReleaseLinks() throws {
        for link in [
            "https://github.com/pasrom/meeting-transcriber/releases/tag/v1.0.0",
            Self.dmgLink,
            "HTTPS://GitHub.com/pasrom/meeting-transcriber/releases",
        ] {
            try XCTAssertTrue(UpdateInstallRoute.isTrustedReleaseURL(XCTUnwrap(URL(string: link))), link)
        }
    }

    func testTrustedReleaseURLRejectsEverythingElse() throws {
        for link in [
            "http://github.com/pasrom/meeting-transcriber/releases",
            "https://evil.example/app.dmg",
            "https://github.com.evil.example/app.dmg",
            "https://evilgithub.com/app.dmg",
            "https://objects.githubusercontent.com/app.dmg",
            "https://github.com@evil.example/",
            "https://user:pass@github.com/pasrom/meeting-transcriber/releases",
            "https://github.com:8443/pasrom/meeting-transcriber/releases",
            "javascript:alert(1)",
            "file:///Applications/Calculator.app",
            "x-apple.systempreferences:com.apple.preference.security",
        ] {
            try XCTAssertFalse(UpdateInstallRoute.isTrustedReleaseURL(XCTUnwrap(URL(string: link))), link)
        }
    }

    func testReleasesPageIsTrusted() {
        XCTAssertTrue(UpdateInstallRoute.isTrustedReleaseURL(UpdateInstallRoute.releasesPage))
        XCTAssertEqual(UpdateInstallRoute.releasesPage.absoluteString, Self.releasesPage)
    }

    // MARK: - perform

    func testHomebrewRouteCopiesCommand() {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("UpdateInstallRouteTests-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }

        UpdateInstallRoute.homebrew(command: "brew upgrade --cask meeting-transcriber")
            .perform(pasteboard: pasteboard)

        XCTAssertEqual(pasteboard.string(forType: .string), "brew upgrade --cask meeting-transcriber")
    }

    // MARK: - UpdateChecker wiring

    func testCheckerRouteFollowsInstalledCask() throws {
        let checker = UpdateChecker(provider: MockUpdateProvider(), installedCask: .stable)

        XCTAssertEqual(
            try checker.installRoute(for: release()),
            .homebrew(command: "brew update && brew upgrade --cask pasrom/meeting-transcriber/meeting-transcriber"),
        )
    }
}
