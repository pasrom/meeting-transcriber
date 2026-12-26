@testable import Core
@testable import MeetingTranscriber
import XCTest

/// What the list of models a server returns does to the model that is set.
@MainActor
final class FetchedModelsTests: XCTestCase {
    /// Answers for one made-up host only, since it is registered for the shared session.
    private final class ModelServer: URLProtocol {
        static let host = "models.invalid"

        override static func canInit(with request: URLRequest) -> Bool {
            request.url?.host() == host
        }

        override static func canonicalRequest(for request: URLRequest) -> URLRequest {
            request
        }

        override func startLoading() {
            guard let url = request.url,
                  let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else { return }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Self.list(url))
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}

        /// The models are the first part of the path, separated by commas.
        private static func list(_ url: URL) -> Data {
            let models = url.pathComponents[1].split(separator: ",").map { #"{"id":"\#($0)"}"# }
            return Data(#"{"data":[\#(models.joined(separator: ","))]}"#.utf8)
        }
    }

    override func setUp() async throws {
        try await super.setUp()
        URLProtocol.registerClass(ModelServer.self)
    }

    override func tearDown() async throws {
        URLProtocol.unregisterClass(ModelServer.self)
        try await super.tearDown()
    }

    /// A list can leave out a model that works all the same, and looking at the
    /// pane is enough to fetch it.
    func testOnlyAModelNobodyChoseIsReplaced() async throws {
        let expected = [
            "my-model": "my-model", "model-b": "model-b",
            "": "model-a", "  ": "model-a", AppSettings.defaultOpenAIModel: "model-a",
        ]
        for (saved, model) in expected {
            let settings = try makeIsolatedSettings()
            settings.openAIEndpoint = "http://\(ModelServer.host)/model-a,model-b/v1"
            settings.openAIModel = saved
            await MeetingNotesSettingsView(settings: settings).fetchModels()
            XCTAssertEqual(settings.openAIModel, model, "saved: \"\(saved)\"")
        }
    }

    /// Ollama lists every model with its tag and takes a name without one for
    /// ":latest", so the default is there although the list does not have it.
    func testANameWithoutATagIsListedAsLatest() async throws {
        for (tag, model) in [("latest", AppSettings.defaultOpenAIModel), ("70b", "\(AppSettings.defaultOpenAIModel):70b")] {
            let settings = try makeIsolatedSettings()
            settings.openAIEndpoint = "http://\(ModelServer.host)/model-a,\(AppSettings.defaultOpenAIModel):\(tag)/v1"
            await MeetingNotesSettingsView(settings: settings).fetchModels()
            XCTAssertEqual(settings.openAIModel, model, tag)
        }
    }
}
