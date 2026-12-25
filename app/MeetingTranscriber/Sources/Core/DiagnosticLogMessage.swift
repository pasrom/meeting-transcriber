import Foundation

/// Privacy of one interpolated log value.
///
/// Call sites keep writing `privacy: .public` the way they did with
/// `OSLogPrivacy`. These cases are ours, so a change to Apple's internal
/// type cannot turn a public value into `<private>` in an installed app.
package enum LogPrivacy: Sendable {
    case auto
    case `public`
    case `private`
    case sensitive
}

/// Float rendering for one interpolated log value.
///
/// Call sites keep writing `format: .fixed(precision:)`. The precision is
/// stored on the enum, so the diagnostic line honours what was asked for.
package enum LogFloatFormat: Sendable, Equatable {
    case fixedPrecision(Int?)

    package static var fixed: Self {
        .fixedPrecision(nil)
    }

    package static func fixed(precision: Int) -> Self {
        .fixedPrecision(precision)
    }
}

/// A log line whose interpolations keep os_log privacy.
///
/// A value with no `privacy:` is private when os_log would redact it: dynamic
/// strings and objects. Integers, floating-point values and booleans stay
/// visible, matching `.auto`. `privacy: .public` keeps a value
/// visible. Anything else is stored and written to the unified log as
/// `<private>`.
package struct DiagnosticLogMessage: ExpressibleByStringLiteral, ExpressibleByStringInterpolation, Sendable {
    /// The line with private interpolations replaced by `<private>`.
    package let text: String

    package init(stringLiteral value: String) {
        text = value
    }

    package init(stringInterpolation: StringInterpolation) {
        text = stringInterpolation.text
    }

    /// A line that is already rendered and contains nothing private.
    package init(_ text: String) {
        self.text = text
    }

    package struct StringInterpolation: StringInterpolationProtocol {
        var text = ""

        package init(literalCapacity: Int, interpolationCount: Int) {
            text.reserveCapacity(literalCapacity + interpolationCount * 8)
        }

        package mutating func appendLiteral(_ literal: String) {
            text += literal
        }

        package mutating func appendInterpolation(_ value: some Any, privacy: LogPrivacy = .auto) {
            text += DiagnosticLogRedaction.render(value, privacy: privacy)
        }

        package mutating func appendInterpolation(
            _ value: Double,
            format: LogFloatFormat,
            privacy: LogPrivacy = .auto,
        ) {
            text += DiagnosticLogRedaction.render(value, format: format, privacy: privacy)
        }

        package mutating func appendInterpolation(
            _ value: Float,
            format: LogFloatFormat,
            privacy: LogPrivacy = .auto,
        ) {
            text += DiagnosticLogRedaction.render(Double(value), format: format, privacy: privacy)
        }
    }
}

/// Renders one interpolation the way the diagnostic store and the unified log
/// should show it.
enum DiagnosticLogRedaction {
    static func render(_ value: some Any, privacy: LogPrivacy) -> String {
        shows(value, privacy: privacy) ? describe(value) : "<private>"
    }

    static func render(_ value: Double, format: LogFloatFormat, privacy: LogPrivacy) -> String {
        guard shows(value, privacy: privacy) else { return "<private>" }
        return format.render(value)
    }

    /// `.public` is always visible. `.auto` follows os_log: scalars are
    /// visible, strings and objects are not. `.private` and `.sensitive` hide
    /// the value.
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
