// swift-tools-version: 6.2
import PackageDescription

// The app package's warnings-as-errors gate, with its limit for a whole body at
// 300 ms: the app raises its own to 1000 ms because of its large `@Observable`
// types (reason in app/MeetingTranscriber/Package.swift, as for the limit on
// expressions), which this package does not have. `treatAllWarnings(as:)` is what
// pins the manifest to tools-version 6.2; it does not exist in 6.0.
//
// One caveat, because the failure is not obvious from the error text: Xcode
// passes `-suppress-warnings` to any package it builds as a dependency, and
// that conflicts outright with the `-warnings-as-errors` below, so an
// `xcodebuild` of the app fails on this target before compiling anything.
// Build it with `SWIFT_SUPPRESS_WARNINGS=NO`, as CI's analyze job does.
// `swift build` and `swift test` are unaffected, which is every other path
// the repo uses, the release build included.
#if compiler(>=6.4)
    let expressionGate = "-warn-long-expression-type-checking-scopes=10000"
#else
    let expressionGate = "-warn-long-expression-type-checking=300"
#endif
let strictSwiftSettings: [SwiftSetting] = [
    .treatAllWarnings(as: .error),
    // `unsafeFlags` is legal only because the app consumes this library by
    // path; SwiftPM rejects it in a package resolved from a URL.
    .unsafeFlags([
        "-Xfrontend", "-warn-long-function-bodies=300",
        "-Xfrontend", expressionGate,
    ]),
    .enableUpcomingFeature("ExistentialAny"),
]

let package = Package(
    name: "AudioTapLib",
    platforms: [.macOS("14.2")],
    products: [
        .library(name: "AudioTapLib", targets: ["AudioTapLib"]),
    ],
    targets: [
        // Objective-C shim that bridges NSExceptions (e.g. from
        // installTapOnBus) into Swift-catchable NSErrors. See header.
        .target(
            name: "CExceptionCatcher",
            path: "Sources/CExceptionCatcher"
        ),
        // The microphone's IO proc and the ring it fills, in C because it runs
        // on the HAL's realtime thread. See header.
        .target(
            name: "CMicInput",
            path: "Sources/CMicInput"
        ),
        .target(
            name: "AudioTapLib",
            dependencies: ["CExceptionCatcher", "CMicInput"],
            path: "Sources",
            exclude: ["CExceptionCatcher", "CMicInput"],
            swiftSettings: strictSwiftSettings
        ),
        .testTarget(
            name: "AudioTapLibTests",
            dependencies: ["AudioTapLib", "CExceptionCatcher", "CMicInput"],
            path: "Tests",
            swiftSettings: strictSwiftSettings
        ),
    ]
)
