import Foundation

/// A currently available physical microphone eligible for strict priority capture.
public struct RankedMicDevice: Sendable {
    public let uid: String
    public let name: String

    public init(uid: String, name: String) {
        self.uid = uid
        self.name = name
    }

    public static func available() -> [Self] {
        SafeMicInput.catalog()
    }
}
