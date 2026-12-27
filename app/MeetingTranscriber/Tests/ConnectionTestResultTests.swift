@testable import MeetingTranscriber
import XCTest

final class ConnectionTestResultTests: XCTestCase {
    func testAConnectionNamesTheModelsItFound() {
        let texts = [0, 1, 2].map { count -> String in
            guard case let .success(text) = ConnectionTestResult.connected(modelCount: count) else { return "failure" }
            return text
        }
        XCTAssertEqual(texts, ["Connected", "Connected (1 model)", "Connected (2 models)"])
    }
}
