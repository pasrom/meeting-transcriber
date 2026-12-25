@testable import AudioTapLib
import os.log
import XCTest

final class LoggerPrivacyTests: XCTestCase {
    func testUnannotatedStringIsPrivateAndPublicStringStaysVisible() {
        let message = TapLogMessage(
            "title=\("meeting-title") channel=\("mic", privacy: .public) count=\(2)",
        )
        XCTAssertEqual(message.text, "title=<private> channel=mic count=2")
    }

    func testPublicFloatFormatKeepsTheRequestedPrecision() {
        let oneDecimal = TapLogMessage(
            "gain=\(1.26, format: .fixed(precision: 1), privacy: .public)",
        )
        let twoDecimals = TapLogMessage(
            "gain=\(1.26, format: .fixed(precision: 2), privacy: .public)",
        )
        XCTAssertEqual(oneDecimal.text, "gain=1.3")
        XCTAssertEqual(twoDecimals.text, "gain=1.26")
    }

    func testSensitiveAndPrivateValuesAreHidden() {
        let message = TapLogMessage(
            "secret=\("token", privacy: .sensitive) hidden=\("token", privacy: .private)",
        )
        XCTAssertEqual(message.text, "secret=<private> hidden=<private>")
    }

    func testInstalledSinkReceivesTheRedactedLine() {
        let received = RecordBox()
        AudioTapLogSink.install { record in
            received.append(record.message)
        }
        defer { AudioTapLogSink.install(nil) }

        Logger(subsystem: "com.meetingtranscriber.audiotap", category: "LoggerPrivacyTests")
            .info("device=\("Built-in Microphone")")

        XCTAssertEqual(received.messages, ["device=<private>"])
    }

    func testFixedFloatFormatWithoutPrecisionUsesSixDecimals() {
        let value: Float = 1.25
        let message = TapLogMessage(
            "gain=\(value, format: .fixed, privacy: .public)",
        )
        XCTAssertEqual(message.text, "gain=1.250000")
    }

    func testPreRenderedLineKeepsItsText() {
        let rendered = "already-rendered-line"
        XCTAssertEqual(TapLogMessage(rendered).text, rendered)
    }

    func testLogAtEachLevelDeliversTheMappedNameToTheSink() {
        let received = RecordBox()
        AudioTapLogSink.install { record in
            received.append("\(record.level) \(record.message)")
        }
        defer { AudioTapLogSink.install(nil) }

        let logger = Logger(subsystem: "com.meetingtranscriber.audiotap", category: "LoggerPrivacyTests")
        let cases: [(OSLogType, String)] = [
            (.debug, "debug"),
            (.info, "info"),
            (.default, "notice"),
            (.error, "error"),
            (.fault, "fault"),
        ]
        for (level, name) in cases {
            logger.log(level: level, "device=\("Built-in Microphone")")
            XCTAssertEqual(Logger.levelName(level), name)
        }
        XCTAssertEqual(Logger.levelName(OSLogType(99)), "undefined")

        XCTAssertEqual(
            received.messages,
            cases.map { "\($0.1) device=<private>" },
        )
    }
}

/// Collects sink messages. The sink handler is `@Sendable`, so the array sits
/// behind a lock.
private final class RecordBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []

    var messages: [String] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func append(_ message: String) {
        lock.lock()
        storage.append(message)
        lock.unlock()
    }
}
