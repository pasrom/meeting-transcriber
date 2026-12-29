// swift-tools-version: 6.2

import PackageDescription

// Type-check gate for every target. Surfaces accidental compile-time blowups:
// pathological generic-overload search or deeply nested SwiftUI builders take
// seconds to type-check.
//
// The gate for a single expression counts solver scopes, not milliseconds: the
// count is the same on every machine and under any load, and it leaves out the
// lazy `@Observable` expansion of a type declared in another file, which a
// timer charges to whichever expression first touches the type in a compile
// job. 10,000 is some tens of ms on an M-series Mac; the most expensive expression
// here stands at about 3,500 (`-warn-long-expression-type-checking-scopes=200`
// lists the top ones).
//
// The timer on whole bodies stays as a coarse net, since no scope count exists
// for a body. It is charged for that expansion too: for `AppSettings` and
// `PipelineQueue` about 50 to 70 ms each, so a 10-line body that touches both
// measures over 100 ms on its own, and 300 to 430 ms on a loaded CI runner
// while the body itself takes 1 ms. Rewriting the body only moves the cost to
// the next first toucher, hence 1000 ms and not the 100 ms often recommended.
//
// The scope flag arrived with Swift 6.4 (Xcode 27), and an older compiler
// rejects it as unknown, so Xcode 26 keeps the timer for expressions as well.
#if compiler(>=6.4)
    let expressionGate = "-warn-long-expression-type-checking-scopes=10000"
#else
    let expressionGate = "-warn-long-expression-type-checking=1000"
#endif
let typeCheckGate: SwiftSetting = .unsafeFlags([
    "-Xfrontend", "-warn-long-function-bodies=1000",
    "-Xfrontend", expressionGate,
])

let package = Package(
    name: "MeetingTranscriber",
    platforms: [.macOS("14.2")],
    dependencies: [
        .package(url: "https://github.com/nalexn/ViewInspector", from: "0.10.5"),
        .package(url: "https://github.com/pointfreeco/swift-snapshot-testing", from: "1.19.1"),
        .package(url: "https://github.com/argmaxinc/WhisperKit.git", from: "1.2.0"),
        // Floor 0.18.8: `CohereModelVariant.requiredFiles` names the v5 decoders,
        // and 0.18.7 knows neither them nor Nano's own file set.
        //
        // Before that, 0.18.7: Cohere Transcribe's word times (`wordTimings`)
        // and the corrected 2.0 exports first ship there.
        //
        // Before that, 0.17.4, for two reasons. API: `Nemotron3Diarizer` streaming
        // (`appendAudio` / `finishStream`) exists since 0.17.0. Behaviour:
        // the Nemotron 3 bundles that 0.17.0 to 0.17.3 load do not compile for
        // the Neural Engine on M3-class Macs (upstream issue 951); 0.17.2
        // stops the resulting first-prediction failure by retrying without the
        // fixed output buffers, and 0.17.4 loads the re-exported
        // `monolithic/v2` bundles that compile there. It also keeps the older
        // 0.15.5 floor, below which the offline diarizer silently ignores the
        // `computeUnits` passed to `prepareModels` and falls back to Metal.
        .package(url: "https://github.com/FluidInference/FluidAudio.git", from: "0.18.8"),
        .package(path: "../../tools/audiotap"),
    ],
    targets: [
        // LocalVQE echo-cancellation library (C API over a static xcframework).
        // SwiftPM downloads the artifact from a pinned release asset and
        // verifies it against the checksum before linking; no binary lives in
        // this repository. The artifact is genuinely static — the linked app
        // gains no new dynamic-library dependencies (otool -L shows system
        // libraries only).
        // Hosted on a release of our own vendor repository because upstream
        // publishes no macOS artifact at all. Checksum-pinned, so a swapped
        // asset fails the build rather than shipping silently; the exposure
        // that remains is availability, since the asset disappearing breaks
        // `swift build` for everyone including CI. Mirror it before relying on
        // this for a release.
        //
        // Its headers sit in `Headers/CLocalVQE/`, not at the root of
        // `Headers/`, and a rebuild must keep it that way. For a static-library
        // slice xcodebuild stages every artifact's `Headers/*` into one shared
        // `include/` directory, so two xcframeworks with a root-level
        // `module.modulemap` write the same path and the build dies with
        // "Multiple commands produce". FluidAudio started shipping a binary
        // target in 0.15.6 and hit exactly that. `swift build` never noticed,
        // because it passes each artifact's Headers directory as its own `-I`,
        // which is why this can only fail in Xcode and in the analyze lane.
        .binaryTarget(
            name: "CLocalVQE",
            url: "https://github.com/pasrom/localvqe-xcframework/releases/download/1.0.3/LocalVQE.xcframework.zip",
            checksum: "15a7503e7d764012ee955ba04cef78a0b24f8d51856fc85b96d9be49d38624ba"
        ),
        // The lowest layer (settings, paths, logging, small value types), cut
        // out as its own module so the compiler enforces that it uses no other
        // layer. What the layers above use from it is `package`, not `public`:
        // one package, no API promise. Same Swift settings as the app target.
        .target(
            name: "Core",
            path: "Sources/Core",
            swiftSettings: [
                .treatAllWarnings(as: .error),
                typeCheckGate,
                .enableUpcomingFeature("ExistentialAny"),
            ]
        ),
        // Capture (DualSourceRecorder over AudioTapLib), mixing and import,
        // channel health and echo cancellation over LocalVQE, cut out the same
        // way so the compiler enforces that it uses no layer but Core. Same
        // Swift settings as the app target.
        .target(
            name: "Audio",
            dependencies: [
                "Core",
                .product(name: "AudioTapLib", package: "audiotap"),
                "CLocalVQE",
            ],
            path: "Sources/Audio",
            swiftSettings: [
                .treatAllWarnings(as: .error),
                typeCheckGate,
                .enableUpcomingFeature("ExistentialAny"),
            ],
            linkerSettings: [
                // CLocalVQE is C++ inside and uses Accelerate for its FFT.
                // A static archive carries no autolink hints, so the consumer
                // has to name both dependencies explicitly (proven necessary
                // in the vendoring link spike). Declared here, on the lowest
                // target that links it, so every product that links Audio
                // (the app, the test bundle) gets them. The app target also
                // calls the CLocalVQE C API directly
                // (Sources/App/LiveCaptionEchoCanceller.swift) and gets the
                // flags through Audio.
                .linkedLibrary("c++"),
                .linkedFramework("Accelerate"),
            ]
        ),
        // The ASR engines (WhisperKit, Parakeet, Cohere), diarization, VAD,
        // speaker matching, live caption sessions and the echo verdict, cut out
        // the same way so the compiler enforces that they use no layer but Core
        // and Audio. Same Swift settings as the app target.
        //
        // Not named `Speech`: Apple's framework has that name, and SwiftPM puts
        // our modules ahead of the SDK's on the search path, so neither the app
        // nor a dependency built after ours could import Apple's any more
        // (swift-custom-dump, from swift-snapshot-testing, does).
        .target(
            name: "SpeechProcessing",
            dependencies: [
                "Core",
                "Audio",
                .product(name: "WhisperKit", package: "WhisperKit"),
                .product(name: "FluidAudio", package: "FluidAudio"),
                .product(name: "AudioTapLib", package: "audiotap"),
            ],
            path: "Sources/SpeechProcessing",
            swiftSettings: [
                .treatAllWarnings(as: .error),
                typeCheckGate,
                .enableUpcomingFeature("ExistentialAny"),
            ]
        ),
        // The meeting detectors and the browser-meeting consent prompt, cut out
        // the same way so the compiler enforces that they use no layer but
        // Core. AudioTapLib is for Core Audio process objects. Same Swift
        // settings as the app target.
        .target(
            name: "Detection",
            dependencies: [
                "Core",
                .product(name: "AudioTapLib", package: "audiotap"),
            ],
            path: "Sources/Detection",
            swiftSettings: [
                .treatAllWarnings(as: .error),
                typeCheckGate,
                .enableUpcomingFeature("ExistentialAny"),
            ]
        ),
        // Meeting-notes generation (Claude CLI, OpenAI-compatible), its
        // templates and the Notion export, cut out the same way so the
        // compiler enforces that it uses no layer but Core. Same Swift
        // settings as the app target.
        .target(
            name: "ProtocolGen",
            dependencies: ["Core"],
            path: "Sources/ProtocolGen",
            swiftSettings: [
                .treatAllWarnings(as: .error),
                typeCheckGate,
                .enableUpcomingFeature("ExistentialAny"),
            ]
        ),
        // The queue and its stages, jobs and snapshots, speaker naming, the
        // watch loop, permission health and recording retention, cut out the
        // same way so the compiler enforces that they use neither the
        // automation API nor the app. Same Swift settings as the app target.
        .target(
            name: "Pipeline",
            dependencies: [
                "Core",
                "Audio",
                "SpeechProcessing",
                "Detection",
                "ProtocolGen",
                .product(name: "WhisperKit", package: "WhisperKit"),
                .product(name: "FluidAudio", package: "FluidAudio"),
                .product(name: "AudioTapLib", package: "audiotap"),
            ],
            path: "Sources/Pipeline",
            swiftSettings: [
                .treatAllWarnings(as: .error),
                typeCheckGate,
                .enableUpcomingFeature("ExistentialAny"),
            ]
        ),
        // The debug RPC server and the `/v1` automation API, cut out the same
        // way so the compiler enforces that they use everything below the app
        // but never the app. Same Swift settings as the app target. Every file
        // is `#if !APPSTORE`, so the App Store build compiles this target to
        // empty objects; a manifest cannot see that flag, which arrives as
        // `-Xswiftc -DAPPSTORE`, so the target is always declared.
        .target(
            name: "Automation",
            dependencies: [
                "Core",
                "Audio",
                "SpeechProcessing",
                "Detection",
                "ProtocolGen",
                "Pipeline",
            ],
            path: "Sources/Automation",
            swiftSettings: [
                .treatAllWarnings(as: .error),
                typeCheckGate,
                .enableUpcomingFeature("ExistentialAny"),
            ]
        ),
        .executableTarget(
            name: "MeetingTranscriber",
            dependencies: [
                "Core",
                "Audio",
                "SpeechProcessing",
                "Detection",
                "ProtocolGen",
                "Pipeline",
                "Automation",
                .product(name: "WhisperKit", package: "WhisperKit"),
                .product(name: "FluidAudio", package: "FluidAudio"),
                .product(name: "AudioTapLib", package: "audiotap"),
                "CLocalVQE",
            ],
            path: "Sources",
            // Assets.xcassets is never compiled as a catalog, by SPM or anything
            // else: scripts/build_release.sh copies the PNGs out of its
            // AppIcon.appiconset and turns them into AppIcon.icns with
            // `iconutil -c icns`. Excluding it silences "unhandled file" warnings
            // without changing the runtime bundle.
            exclude: ["Info.plist", "Assets.xcassets", "Core", "Audio", "SpeechProcessing", "Detection", "ProtocolGen", "Pipeline", "Automation"],
            // Treat any new compiler warning as a build failure so deprecations
            // and concurrency hints are caught at PR time, not on a future
            // dependency bump. Scoped to our targets only — does not propagate
            // to WhisperKit/FluidAudio.
            swiftSettings: [
                .treatAllWarnings(as: .error),
                typeCheckGate,
                .enableUpcomingFeature("ExistentialAny"),
            ]
        ),
        // Only linked into the test bundle, which needs a hook that Swift does
        // not have; see TestBundleLoad.m.
        .target(name: "TestSupport", path: "TestSupport"),
        .testTarget(
            name: "MeetingTranscriberTests",
            dependencies: [
                "TestSupport",
                "MeetingTranscriber",
                "Core",
                "Audio",
                "SpeechProcessing",
                "Detection",
                "ProtocolGen",
                "Pipeline",
                "Automation",
                "ViewInspector",
                .product(name: "SnapshotTesting", package: "swift-snapshot-testing"),
            ],
            path: "Tests",
            // __Snapshots__ is the SnapshotTesting reference-image directory.
            // Tests load these via filesystem path at runtime, not via the
            // bundle, so SPM doesn't need to package them as resources.
            exclude: ["Fixtures", "__Snapshots__"],
            swiftSettings: [
                .treatAllWarnings(as: .error),
                typeCheckGate,
                .enableUpcomingFeature("ExistentialAny"),
            ]
        ),
    ],
    swiftLanguageModes: [.v6]
)
