@testable import MeetingTranscriber
import XCTest

/// Reads an answer as GitHub gives it. The fields are those of the v0.11.0
/// release, less the ones that name accounts and repeat URLs.
final class GitHubReleaseProviderTests: XCTestCase {
    private static let release = """
    {
      "url": "https://api.github.com/repos/pasrom/meeting-transcriber/releases/488163699",
      "html_url": "https://github.com/pasrom/meeting-transcriber/releases/tag/v0.11.0",
      "id": 488163699,
      "tag_name": "v0.11.0",
      "target_commitish": "main",
      "name": "v0.11.0",
      "draft": false,
      "immutable": false,
      "prerelease": false,
      "created_at": "2026-12-18T16:13:52Z",
      "published_at": "2026-12-18T16:23:08Z",
      "assets": [
        {
          "id": 901944330,
          "name": "MeetingTranscriber-0.11.0.dmg",
          "label": "",
          "content_type": "raw",
          "state": "uploaded",
          "size": 20432685,
          "browser_download_url": "https://github.com/pasrom/meeting-transcriber/releases/download/v0.11.0/MeetingTranscriber-0.11.0.dmg"
        }
      ],
      "body": "## What's Changed",
      "mentions_count": 4
    }
    """

    /// Answers `path` of the repository with `body`, everything else with 404.
    private func makeProvider(answering path: String, _ body: String) -> GitHubReleaseProvider {
        MockURLProtocol.handler = { request in
            let url = request.url! // swiftlint:disable:this force_unwrapping
            let isAsked = url.absoluteString == "https://api.github.com/repos/pasrom/meeting-transcriber/\(path)"
            // swiftlint:disable:next force_unwrapping
            let response = HTTPURLResponse(url: url, statusCode: isAsked ? 200 : 404, httpVersion: nil, headerFields: nil)!
            return (response, Data(body.utf8))
        }
        addTeardownBlock { MockURLProtocol.handler = nil }
        return GitHubReleaseProvider(session: MockURLProtocol.makeSession())
    }

    func testTheLatestReleaseIsRead() async throws {
        let release = try await makeProvider(answering: "releases/latest", Self.release).latestRelease()

        XCTAssertEqual(release, try ReleaseInfo(
            tagName: "v0.11.0",
            name: "v0.11.0",
            prerelease: false,
            htmlURL: XCTUnwrap(URL(string: "https://github.com/pasrom/meeting-transcriber/releases/tag/v0.11.0")),
            dmgURL: URL(
                string: "https://github.com/pasrom/meeting-transcriber/releases/download/v0.11.0/MeetingTranscriber-0.11.0.dmg",
            ),
        ))
    }

    func testTheListOfReleasesIsRead() async throws {
        let beta = Self.release
            .replacingOccurrences(of: "v0.11.0", with: "v0.12.0-rc1")
            .replacingOccurrences(of: "\"prerelease\": false", with: "\"prerelease\": true")
        let releases = try await makeProvider(answering: "releases", "[\(beta), \(Self.release)]").allReleases()

        XCTAssertEqual(releases.map(\.tagName), ["v0.12.0-rc1", "v0.11.0"])
        XCTAssertEqual(releases.map(\.prerelease), [true, false])
    }
}
