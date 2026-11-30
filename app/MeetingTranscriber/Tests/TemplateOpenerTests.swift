@testable import MeetingTranscriber
import XCTest

/// The real opener's lookups. They only ask LaunchServices; nothing here opens a
/// file, reveals one or shows a panel.
@MainActor
final class TemplateOpenerTests: XCTestCase {
    func testAnAppEveryMacHasResolvesByItsBundleIdentifier() throws {
        let textEdit = try XCTUnwrap(TemplateOpener.live.installedApp("com.apple.TextEdit"))

        XCTAssertEqual(textEdit.bundleIdentifier, "com.apple.TextEdit")
        XCTAssertEqual(textEdit.name, "TextEdit")
        XCTAssertEqual(textEdit.url.pathExtension, "app")
    }

    func testAnUnknownBundleIdentifierResolvesToNone() {
        XCTAssertNil(TemplateOpener.live.installedApp("invalid.meetingtranscriber.no-such-app"))
    }

    /// No template file exists anywhere here: the lookups go by the Markdown
    /// content type, not by a file. Which apps open Markdown is the Mac's
    /// business: a fresh runner may have none registered, and then there is
    /// nothing to compare, so the test skips rather than fail on the machine.
    /// What must hold wherever one is registered: the default is offered too.
    func testTheMarkdownLookupsAnswerWithoutAFile() throws {
        let offered = TemplateOpener.live.markdownApps()
        let defaultApp = TemplateOpener.live.defaultMarkdownApp()
        try XCTSkipIf(
            defaultApp == nil && offered.isEmpty, "no app on this Mac is registered for Markdown files",
        )

        let registered = try XCTUnwrap(defaultApp, "apps are offered for Markdown, so one is the default")
        XCTAssertTrue(offered.contains { $0.bundleIdentifier == registered.bundleIdentifier })
    }
}
