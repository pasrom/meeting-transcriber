@testable import AudioTapLib
import XCTest

/// Pins the helper selection of issue #791; the measurement behind it is on
/// `ChromiumHelperFilter`.
final class ChromiumHelperFilterTests: XCTestCase {
    /// Comet during a call: root 100, audio service 200, video-capture
    /// service 300, a renderer 400 and the GPU process 500.
    private let comet: [pid_t: [String]] = [
        100: ["/Applications/Comet.app/Contents/MacOS/Comet"],
        200: [
            "/Applications/Comet.app/Contents/Frameworks/Comet Framework.framework/Helpers/Comet Helper.app/Contents/MacOS/Comet Helper",
            "--type=utility", "--utility-sub-type=audio.mojom.AudioService", "--lang=en-US",
        ],
        300: [
            "/Applications/Comet.app/Contents/Frameworks/Comet Framework.framework/Helpers/Comet Helper.app/Contents/MacOS/Comet Helper",
            "--type=utility", "--utility-sub-type=video_capture.mojom.VideoCaptureService",
        ],
        400: ["Comet Helper (Renderer)", "--type=renderer", "--lang=en-US"],
        500: ["Comet Helper (GPU)", "--type=gpu-process"],
    ]

    /// Empty for a PID outside the tree, which is what the live reader
    /// returns for a process the kernel will not describe.
    private func cometArguments(_ pid: pid_t) -> [String] {
        comet[pid] ?? []
    }

    // MARK: - role

    func testRootWithoutTypeFlagIsNotAChild() {
        XCTAssertEqual(ChromiumHelperFilter.role(of: cometArguments(100)), .notAChild)
        XCTAssertEqual(ChromiumHelperFilter.role(of: []), .notAChild, "an unreadable argv carries no --type= either")
    }

    func testAudioServiceRoleNeedsBothFlags() {
        XCTAssertEqual(ChromiumHelperFilter.role(of: cometArguments(200)), .audioService)
        XCTAssertEqual(ChromiumHelperFilter.role(of: cometArguments(300)), .otherChild)
        XCTAssertEqual(ChromiumHelperFilter.role(of: cometArguments(400)), .renderer)
        XCTAssertEqual(ChromiumHelperFilter.role(of: cometArguments(500)), .otherChild)
        XCTAssertEqual(
            ChromiumHelperFilter.role(of: ["Helper", "--utility-sub-type=audio.mojom.AudioService"]),
            .notAChild,
            "the sub-type alone is not a Chromium child; only --type= marks one",
        )
        XCTAssertEqual(
            ChromiumHelperFilter.role(of: ["Helper", "--type=renderer", "--utility-sub-type=audio.mojom.AudioService"]),
            .renderer,
        )
    }

    // MARK: - selection

    func testDropsTheVideoCaptureServiceNextToTheAudioService() {
        // The measured failing set of #791: root + audio + video capture.
        let selection = ChromiumHelperFilter.select([100, 200, 300], arguments: cometArguments)
        XCTAssertEqual(selection.kept, [100, 200], "the video-capture service must not be in the tap")
        XCTAssertEqual(selection.dropped, [300])
    }

    func testKeepsOnlyRootAndAudioServiceFromTheWholeHelperTree() {
        let selection = ChromiumHelperFilter.select([100, 400, 300, 200, 500], arguments: cometArguments)
        XCTAssertEqual(selection.kept, [100, 200], "order is the caller's: the root stays first for the aggregate name tag")
        XCTAssertEqual(selection.dropped, [400, 300, 500])
    }

    func testOptedInRendererStaysBesideAudioServiceButVideoAndGPUDrop() {
        let selection = ChromiumHelperFilter.select([100, 400, 300, 200, 500], includeRenderers: true, arguments: cometArguments)
        XCTAssertEqual(selection.kept, [100, 400, 200])
        XCTAssertEqual(selection.dropped, [300, 500])
        XCTAssertEqual(selection.keptRenderers, [400], "the kept renderers are what the tap log line names")
    }

    func testLeavesTheSetAloneWithoutAnAudioService() {
        // A Chromium that has not spawned its audio service yet, or runs audio
        // in-process: no helper is known to be the renderer, so none is dropped,
        // with or without the renderer opt-in.
        for includeRenderers in [false, true] {
            let selection = ChromiumHelperFilter.select([100, 300, 400], includeRenderers: includeRenderers, arguments: cometArguments)
            XCTAssertEqual(selection.kept, [100, 300, 400], "includeRenderers: \(includeRenderers)")
            XCTAssertTrue(selection.dropped.isEmpty, "includeRenderers: \(includeRenderers)")
        }
    }

    func testLeavesNativeAndWebKitProcessesAlone() {
        // Safari and its WebKit XPC helper carry no --type= flag.
        let safari: [pid_t: [String]] = [
            707: ["/Applications/Safari.app/Contents/MacOS/Safari"],
            2032: ["/System/Library/Frameworks/WebKit.framework/Versions/A/XPCServices/com.apple.WebKit.GPU.xpc/Contents/MacOS/com.apple.WebKit.GPU"],
        ]
        let selection = ChromiumHelperFilter.select([707, 2032]) { safari[$0] ?? [] }
        XCTAssertEqual(selection.kept, [707, 2032])
        XCTAssertTrue(selection.dropped.isEmpty)
    }

    func testKeepsAProcessWhoseArgumentsCannotBeRead() {
        // 999 is a process the kernel will not describe: no opinion, so it
        // stays, even though an audio service was found.
        let selection = ChromiumHelperFilter.select([100, 200, 300, 999], arguments: cometArguments)
        XCTAssertEqual(selection.kept, [100, 200, 999])
        XCTAssertEqual(selection.dropped, [300])
    }

    func testKeepsANativeModuleHostNextToTheAudioService() {
        // New Teams: a WebView2 audio service for the shell, while the call
        // media engine runs in a native helper with its own --process_type=
        // flag, not Chromium's --type=. The helper must stay in the tap.
        var tree = comet
        tree[600] = ["Microsoft Teams ModuleHost", "--process_type=native_module", "--module_name=SlimCore"]
        let selection = ChromiumHelperFilter.select([100, 200, 300, 600]) { tree[$0] ?? [] }
        XCTAssertEqual(selection.kept, [100, 200, 600])
        XCTAssertEqual(selection.dropped, [300])
    }

    func testKeepsEveryAudioServiceWhenThereAreSeveral() {
        // Two Chromium apps grouped under one root is not a real layout, but
        // two audio services must both stay rather than the first winning.
        var tree = comet
        tree[600] = ["Helper", "--type=utility", "--utility-sub-type=audio.mojom.AudioService"]
        let selection = ChromiumHelperFilter.select([100, 200, 300, 600]) { tree[$0] ?? [] }
        XCTAssertEqual(selection.kept, [100, 200, 600])
    }

    // MARK: - audioRelevantPIDs, the live form

    /// Children whose argv carries the given Chromium flags after `bash -c`'s
    /// script, returned once the kernel reports exactly those argvs. `bash`
    /// rather than `/bin/sh`, which is a shim that execs the real shell: one
    /// run with `/bin/sh` saw no audio service in the live read, the cause not
    /// pinned down. `sleep` runs in the background and `bash` waits for it
    /// rather than exec'ing it, which would replace the argv being read; the
    /// trap takes `sleep` down with `bash` at teardown instead of orphaning it.
    private func spawnChildren(flags: [[String]]) throws -> [pid_t] {
        var expected: [pid_t: [String]] = [:]
        var pids: [pid_t] = []
        for childFlags in flags {
            let arguments = ["-c", "trap 'kill $!; exit' TERM; sleep 30 & wait"] + childFlags
            let child = Process()
            child.executableURL = URL(fileURLWithPath: "/bin/bash")
            child.arguments = arguments
            child.standardOutput = FileHandle.nullDevice
            child.standardError = FileHandle.nullDevice
            try child.run()
            addTeardownBlock {
                child.terminate()
                child.waitUntilExit()
            }
            expected[child.processIdentifier] = ["/bin/bash"] + arguments
            pids.append(child.processIdentifier)
        }
        let deadline = Date().addingTimeInterval(5)
        var pending = pids
        repeat {
            pending = pending.filter { ProcessArguments.live($0) != expected[$0] }
            if !pending.isEmpty { usleep(10000) }
        } while !pending.isEmpty && Date() < deadline
        XCTAssertTrue(pending.isEmpty, "the argv of \(pending) never became readable")
        return pids
    }

    func testTheLiveFormPassesTheRendererOptInOn() throws {
        // Real processes, so the public entry point is covered as the recorder
        // calls it, argv read from the kernel and all. This test process has no
        // `--type=` and stands in for the app root.
        let children = try spawnChildren(flags: [
            ["--type=utility", "--utility-sub-type=audio.mojom.AudioService"],
            ["--type=renderer"],
            ["--type=gpu-process"],
        ])
        let (audio, renderer) = (children[0], children[1])
        let pids = [getpid()] + children

        XCTAssertEqual(
            ChromiumHelperFilter.audioRelevantPIDs(pids, includeRenderers: true),
            [getpid(), audio, renderer],
            "with the opt-in the renderer must stay beside the audio service",
        )
        XCTAssertEqual(
            ChromiumHelperFilter.audioRelevantPIDs(pids),
            [getpid(), audio],
            "without it the renderer goes like any other helper",
        )
    }

    // MARK: - KERN_PROCARGS2 layout

    private func procargs2(argc: Int32, executable: String, arguments: [String], environment: [String]) -> [UInt8] {
        var bytes = withUnsafeBytes(of: argc) { Array($0) }
        bytes += Array(executable.utf8) + [0, 0, 0]
        for argument in arguments {
            bytes += Array(argument.utf8) + [0]
        }
        for entry in environment {
            bytes += Array(entry.utf8) + [0]
        }
        return bytes
    }

    func testParsesArgumentsAfterTheExecutablePathAndPadding() {
        let bytes = procargs2(
            argc: 3,
            executable: "/Applications/Comet.app/Contents/MacOS/Comet Helper",
            arguments: ["Comet Helper", "--type=utility", "--utility-sub-type=audio.mojom.AudioService"],
            environment: ["HOME=/Users/x", "--type=renderer"],
        )
        XCTAssertEqual(
            ProcessArguments.parse(procargs2: bytes),
            ["Comet Helper", "--type=utility", "--utility-sub-type=audio.mojom.AudioService"],
            "the environment after argv must not be read as arguments",
        )
    }

    func testRejectsABufferShortOfItsArgumentCount() {
        let bytes = procargs2(argc: 3, executable: "/bin/x", arguments: ["x", "--type=utility"], environment: [])
        XCTAssertTrue(ProcessArguments.parse(procargs2: bytes).isEmpty, "a truncated read must not pass as complete")
        XCTAssertTrue(ProcessArguments.parse(procargs2: []).isEmpty)
    }

    func testReadsTheOwnProcessArguments() {
        // The one live read a unit test can make: xctest's own argv, which
        // starts with its executable.
        XCTAssertEqual(ProcessArguments.live(getpid()).first, CommandLine.arguments.first)
    }

    func testAProcessTheKernelWillNotDescribeReadsAsNoOpinion() throws {
        // launchd belongs to root; KERN_PROCARGS2 refuses another user's
        // process with EINVAL. Root would be allowed to read it.
        try XCTSkipIf(geteuid() == 0, "running as root, every process is readable")
        XCTAssertTrue(ProcessArguments.live(1).isEmpty)
    }
}
