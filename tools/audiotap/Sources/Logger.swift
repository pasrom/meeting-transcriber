import Foundation
import os.log

/// One capture-library log line handed to the app's diagnostic store.
public struct AudioTapLogRecord: Sendable {
    public let date: Date
    public let level: String
    public let subsystem: String
    public let category: String
    public let message: String

    public init(date: Date, level: String, subsystem: String, category: String, message: String) {
        self.date = date
        self.level = level
        self.subsystem = subsystem
        self.category = category
        self.message = message
    }
}

/// Process-wide sink the app installs so AudioTapLib lines reach the same
/// persistent diagnostics file as the rest of the app. Nil in library tests.
public enum AudioTapLogSink {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var handler: (@Sendable (AudioTapLogRecord) -> Void)?

    public static func install(_ handler: (@Sendable (AudioTapLogRecord) -> Void)?) {
        lock.lock()
        self.handler = handler
        lock.unlock()
    }

    static func emit(_ record: AudioTapLogRecord) {
        lock.lock()
        let current = handler
        lock.unlock()
        current?(record)
    }
}

/// Privacy of one interpolated log value.
///
/// Call sites keep writing `privacy: .public` the way they did with
/// `OSLogPrivacy`. These cases are ours, so a change to Apple's internal
/// type cannot turn a public value into `<private>` in an installed app.
enum LogPrivacy: Sendable {
    case auto
    case `public`
    case `private`
    case sensitive
}

/// Float rendering for one interpolated log value.
///
/// Call sites keep writing `format: .fixed(precision:)`. The precision is
/// stored on the enum, so the diagnostic line honours what was asked for.
enum LogFloatFormat: Sendable, Equatable {
    case fixedPrecision(Int?)

    static var fixed: Self {
        .fixedPrecision(nil)
    }

    static func fixed(precision: Int) -> Self {
        .fixedPrecision(precision)
    }
}

/// A capture-library log line whose interpolations keep os_log privacy.
/// Same rule as the app's `DiagnosticLogMessage`: strings and objects with no
/// `privacy:` are stored as `<private>`, scalars and `privacy: .public` stay
/// visible.
struct TapLogMessage: ExpressibleByStringLiteral, ExpressibleByStringInterpolation, Sendable {
    let text: String

    init(stringLiteral value: String) {
        text = value
    }

    init(stringInterpolation: StringInterpolation) {
        text = stringInterpolation.text
    }

    init(_ text: String) {
        self.text = text
    }

    struct StringInterpolation: StringInterpolationProtocol {
        var text = ""

        init(literalCapacity: Int, interpolationCount: Int) {
            text.reserveCapacity(literalCapacity + interpolationCount * 8)
        }

        mutating func appendLiteral(_ literal: String) {
            text += literal
        }

        mutating func appendInterpolation(_ value: some Any, privacy: LogPrivacy = .auto) {
            text += TapLogRedaction.render(value, privacy: privacy)
        }

        mutating func appendInterpolation(
            _ value: Float,
            format: LogFloatFormat,
            privacy: LogPrivacy = .auto,
        ) {
            text += TapLogRedaction.render(Double(value), format: format, privacy: privacy)
        }

        mutating func appendInterpolation(
            _ value: Double,
            format: LogFloatFormat,
            privacy: LogPrivacy = .auto,
        ) {
            text += TapLogRedaction.render(value, format: format, privacy: privacy)
        }
    }
}

enum TapLogRedaction {
    static func render(_ value: some Any, privacy: LogPrivacy) -> String {
        shows(value, privacy: privacy) ? describe(value) : "<private>"
    }

    static func render(_ value: Double, format: LogFloatFormat, privacy: LogPrivacy) -> String {
        guard shows(value, privacy: privacy) else { return "<private>" }
        return format.render(value)
    }

    static func shows(_ value: some Any, privacy: LogPrivacy) -> Bool {
        switch privacy {
        case .public:
            true

        case .private, .sensitive:
            false

        case .auto:
            isScalar(value)
        }
    }

    private static func isScalar(_ value: some Any) -> Bool {
        switch value {
        case is Bool, is any BinaryInteger, is any BinaryFloatingPoint:
            true

        default:
            false
        }
    }

    private static func describe(_ value: some Any) -> String {
        if let string = value as? String { return string }
        return String(describing: value)
    }
}

extension LogFloatFormat {
    /// C `%f` uses six digits after the decimal when none is asked for.
    static let defaultFixedPrecision = 6

    func render(_ value: Double) -> String {
        switch self {
        case let .fixedPrecision(precision):
            let digits = precision ?? Self.defaultFixedPrecision
            return String(format: "%.\(digits)f", value)
        }
    }
}

/// Capture-library logger: unified log plus `AudioTapLogSink` when the app
/// has installed one. Private interpolations are written as `<private>`.
///
/// Named `Logger` so call sites match `os.Logger`. Inside this type the
/// unified-log handle is spelled `os.Logger`.
struct Logger: Sendable {
    private let logger: os.Logger
    let subsystem: String
    let category: String

    init(subsystem: String, category: String) {
        logger = os.Logger(subsystem: subsystem, category: category)
        self.subsystem = subsystem
        self.category = category
    }

    func info(_ message: TapLogMessage) {
        emit("info", message)
        logger.info("\(message.text, privacy: .public)")
    }

    func warning(_ message: TapLogMessage) {
        emit("warning", message)
        logger.warning("\(message.text, privacy: .public)")
    }

    func error(_ message: TapLogMessage) {
        emit("error", message)
        logger.error("\(message.text, privacy: .public)")
    }

    func log(level: OSLogType, _ message: TapLogMessage) {
        emit(Self.levelName(level), message)
        logger.log(level: level, "\(message.text, privacy: .public)")
    }

    private func emit(_ level: String, _ message: TapLogMessage) {
        AudioTapLogSink.emit(
            AudioTapLogRecord(
                date: Date(),
                level: level,
                subsystem: subsystem,
                category: category,
                message: message.text,
            ),
        )
    }

    static func levelName(_ level: OSLogType) -> String {
        switch level {
        case .debug: "debug"
        case .info: "info"
        case .default: "notice"
        case .error: "error"
        case .fault: "fault"
        default: "undefined"
        }
    }
}
