// swift-tools-version: 6.2
import PackageDescription

// The app package's warnings-as-errors gate, with its limit for a whole body at
// 300 ms: the app raises its own to 1000 ms because of its large `@Observable`
// types (reason in app/MeetingTranscriber/Package.swift, as for the limit on
// expressions), which this package does not have. `treatAllWarnings(as:)` is what
// pins the manifest to tools-version 6.2; it does not exist in 6.0.
#if compiler(>=6.4)
    let expressionGate = "-warn-long-expression-type-checking-scopes=10000"
#else
    let expressionGate = "-warn-long-expression-type-checking=300"
#endif
let strictSwiftSettings: [SwiftSetting] = [
    .treatAllWarnings(as: .error),
    .unsafeFlags([
        "-Xfrontend", "-warn-long-function-bodies=300",
        "-Xfrontend", expressionGate,
    ]),
    .enableUpcomingFeature("ExistentialAny"),
]

let package = Package(
    name: "mt-cli",
    platforms: [.macOS("14.2")],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.3.0"),
    ],
    targets: [
        .executableTarget(
            name: "mt-cli",
            dependencies: [
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            path: "Sources",
            swiftSettings: strictSwiftSettings,
        ),
        .testTarget(
            name: "mt-cli-tests",
            dependencies: ["mt-cli"],
            path: "Tests",
            swiftSettings: strictSwiftSettings,
        ),
    ],
)
