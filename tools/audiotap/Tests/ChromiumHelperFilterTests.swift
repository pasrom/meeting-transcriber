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
        XCTAssertEqual(selection.dropped.map(\.pid), [300])
    }

    func testKeepsOnlyRootAndAudioServiceFromTheWholeHelperTree() {
        let selection = ChromiumHelperFilter.select([100, 400, 300, 200, 500], arguments: cometArguments)
        XCTAssertEqual(selection.kept, [100, 200], "order is the caller's: the root stays first for the aggregate name tag")
        XCTAssertEqual(selection.dropped.map(\.pid), [400, 300, 500])
    }

    func testOptedInRendererStaysBesideAudioServiceButVideoAndGPUDrop() {
        let selection = ChromiumHelperFilter.select([100, 400, 300, 200, 500], includeRenderers: true, arguments: cometArguments)
        XCTAssertEqual(selection.kept, [100, 400, 200])
        XCTAssertEqual(selection.dropped.map(\.pid), [300, 500])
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
        XCTAssertEqual(selection.dropped.map(\.pid), [300])
    }

    func testKeepsANativeModuleHostNextToTheAudioService() {
        // New Teams: a WebView2 audio service for the shell, while the call
        // media engine runs in a native helper with its own --process_type=
        // flag, not Chromium's --type=. The helper must stay in the tap.
        var tree = comet
        tree[600] = ["Microsoft Teams ModuleHost", "--process_type=native_module", "--module_name=SlimCore"]
        let selection = ChromiumHelperFilter.select([100, 200, 300, 600]) { tree[$0] ?? [] }
        XCTAssertEqual(selection.kept, [100, 200, 600])
        XCTAssertEqual(selection.dropped.map(\.pid), [300])
    }

    func testKeepsEveryAudioServiceWhenThereAreSeveral() {
        // Two Chromium apps grouped under one root is not a real layout, but
        // two audio services must both stay rather than the first winning.
        var tree = comet
        tree[600] = ["Helper", "--type=utility", "--utility-sub-type=audio.mojom.AudioService"]
        let selection = ChromiumHelperFilter.select([100, 200, 300, 600]) { tree[$0] ?? [] }
        XCTAssertEqual(selection.kept, [100, 200, 600])
    }

    // MARK: - what the log line names

    func testTheRoleIsTheTypeAndForAUtilityItsSubType() {
        XCTAssertEqual(
            ChromiumHelperFilter.roleLabel(of: cometArguments(300)),
            "utility/video_capture.mojom.VideoCaptureService",
        )
        XCTAssertEqual(ChromiumHelperFilter.roleLabel(of: cometArguments(400)), "renderer")
        XCTAssertEqual(ChromiumHelperFilter.roleLabel(of: cometArguments(500)), "gpu-process")
        XCTAssertEqual(ChromiumHelperFilter.roleLabel(of: ["Helper", "--type=utility"]), "utility")
        XCTAssertEqual(
            ChromiumHelperFilter.roleLabel(of: ["Helper", "--type=renderer", "--utility-sub-type=audio.mojom.AudioService"]),
            "renderer",
            "the sub-type names a utility process and nothing else",
        )
        XCTAssertNil(ChromiumHelperFilter.roleLabel(of: cometArguments(100)), "the root has no role")
    }

    /// The line is unconditional, so nothing but the two role flags may reach
    /// it, and a role value that is not a plain identifier is not passed on.
    func testTheRoleCarriesNoOtherArgument() {
        XCTAssertEqual(
            ChromiumHelperFilter.roleLabel(of: ["/x/Helper", "--lang=en-US", "--type=renderer", "--renderer-client-id=7"]),
            "renderer",
        )
        XCTAssertEqual(ChromiumHelperFilter.roleLabel(of: ["Helper", "--type=/Users/someone/x y"]), "?")
        XCTAssertEqual(
            ChromiumHelperFilter.roleLabel(of: ["Helper", "--type=utility", "--utility-sub-type=a b"]),
            "utility/?",
        )
        XCTAssertEqual(
            ChromiumHelperFilter.roleLabel(of: ["Helper", "--type=" + String(repeating: "a", count: 65)]),
            "?",
        )
        XCTAssertEqual(ChromiumHelperFilter.roleLabel(of: ["Helper", "--type=\u{E9}"]), "?", "a letter, but not ASCII")
        XCTAssertEqual(ChromiumHelperFilter.roleLabel(of: ["Helper", "--type="]), "?", "an empty role says nothing")
    }

    func testTheLogLineNamesEachLeftOutHelperWithItsRole() {
        let selection = ChromiumHelperFilter.select([100, 200, 300, 400, 500], arguments: cometArguments) { "Helper\($0)" }
        XCTAssertEqual(
            ChromiumHelperFilter.logLines(for: selection) { "Helper\($0)" },
            [
                "tapping the Chromium audio service, leaving out 3 other helper(s) [Helper300(300) "
                    + "utility/video_capture.mojom.VideoCaptureService, Helper400(400) renderer, Helper500(500) gpu-process]",
            ],
        )
    }

    func testTheLogLineStillNamesTheRenderersItKeeps() {
        let selection = ChromiumHelperFilter.select(
            [100, 200, 300, 400], includeRenderers: true, arguments: cometArguments,
        ) { "Helper\($0)" }
        XCTAssertEqual(
            ChromiumHelperFilter.logLines(for: selection) { "Helper\($0)" },
            [
                "tapping the Chromium audio service, leaving out 1 other helper(s) "
                    + "[Helper300(300) utility/video_capture.mojom.VideoCaptureService], keeping 1 renderer(s) [Helper400(400)]",
            ],
        )
    }

    /// The left-out helpers carry the name and role read when the selection
    /// was made, which is what the probes check a reused pid against and name.
    func testEachLeftOutHelperCarriesItsNameAndRole() {
        let selection = ChromiumHelperFilter.select([100, 200, 300, 400], arguments: cometArguments) { "Helper\($0)" }
        XCTAssertEqual(selection.dropped, [
            DroppedHelper(pid: 300, name: "Helper300", role: "utility/video_capture.mojom.VideoCaptureService"),
            DroppedHelper(pid: 400, name: "Helper400", role: "renderer"),
        ])
    }

    func testNoLogLineWhenTheSelectionChangedNothing() {
        let selection = ChromiumHelperFilter.select([100, 400], arguments: cometArguments) { "Helper\($0)" }
        XCTAssertEqual(ChromiumHelperFilter.logLines(for: selection) { "Helper\($0)" }, [])
    }

    /// The unified log cuts after 1015 UTF-8 bytes across the call's
    /// interpolated arguments, and Chrome runs a renderer per tab, so a long
    /// list goes out in parts, none of them near that limit, and no helper is
    /// lost or repeated.
    func testALongListIsSplitIntoBoundedLinesThatNameEveryHelperOnce() {
        let lines = linesForRenderers(named: "Comet Helper (Renderer)", count: 60)

        XCTAssertGreaterThan(lines.count, 1)
        for line in lines {
            XCTAssertLessThanOrEqual(line.utf8.count, maxLogLineBytes, line)
        }
        let named = lines.joined().components(separatedBy: "(").dropFirst().compactMap { Int($0.prefix(while: \.isNumber)) }
        XCTAssertEqual(named, Array(1000 ..< 1060))
        XCTAssertTrue(lines[0].hasPrefix("tapping the Chromium audio service, leaving out 60 other helper(s), part 1 of \(lines.count) ["))
    }

    /// Left-out helpers named `count` times `name`, pids from 1000, each of
    /// Chromium `type`, as `logLines` renders them. With `includeRenderers`,
    /// Comet's renderer 400 joins the set, so there is a renderer to keep.
    private func linesForRenderers(
        named name: String, count: Int, type: String = "renderer", includeRenderers: Bool = false,
    ) -> [String] {
        let helpers = (1000 ..< 1000 + count).map { pid_t($0) }
        var tree = comet
        for pid in helpers {
            tree[pid] = ["Helper", "--type=\(type)"]
        }
        let pids = [100, 200] + (includeRenderers ? [400] : []) + helpers
        let selection = ChromiumHelperFilter.select(
            pids, includeRenderers: includeRenderers, arguments: { tree[$0] ?? [] }, name: { _ in name },
        )
        return ChromiumHelperFilter.logLines(for: selection) { _ in name }
    }

    /// The limit is in UTF-8 bytes, and Feishu/Lark helper names can be CJK,
    /// three bytes a character: twenty of them fit in 900 characters and not
    /// in 900 bytes, so the line has to be split all the same.
    func testMultiByteNamesAreBoundedInBytesNotCharacters() {
        let name = "\u{4F01}\u{4E1A}\u{5FAE}\u{4FE1}\u{52A9}\u{624B}\u{6E32}\u{67D3}\u{8FDB}\u{7A0B}"
        let lines = linesForRenderers(named: name, count: 20)
        XCTAssertLessThan(lines.joined().count, maxLogLineBytes, "precondition: short enough in characters")
        XCTAssertGreaterThan(lines.count, 1)
        for line in lines {
            XCTAssertLessThanOrEqual(line.utf8.count, maxLogLineBytes, line)
        }
    }

    /// The packing reserves room for the part label it adds afterwards. Over
    /// a sweep of entry lengths some chunk fills its budget to within a few
    /// bytes, and without the reserve the label would push it over.
    func testEveryChunkStaysInsideTheBudgetWhateverTheEntryLength() {
        for length in 1 ... 60 {
            for line in linesForRenderers(named: String(repeating: "a", count: length), count: 80) {
                XCTAssertLessThanOrEqual(line.utf8.count, maxLogLineBytes, "entry name length \(length)")
            }
        }
    }

    /// The renderers the tap keeps go on lines of their own once the list
    /// is split, so a long left-out list can never push them out.
    func testTheKeptRenderersKeepALineOfTheirOwnWhenTheListIsSplit() {
        let lines = linesForRenderers(named: "Helper", count: 60, type: "gpu-process", includeRenderers: true)

        XCTAssertEqual(lines.last, "tapping the Chromium audio service, keeping 1 renderer(s) [Helper(400)]")
        XCTAssertFalse(lines.dropLast().contains { $0.contains("keeping") })
    }

    // MARK: - tapSelection, the live form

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
        let (audio, renderer, gpu) = (children[0], children[1], children[2])
        let pids = [getpid()] + children
        // Each left-out helper with the name and role read from the live process.
        let leftOutRenderer = DroppedHelper(pid: renderer, name: "bash", role: "renderer")
        let leftOutGPU = DroppedHelper(pid: gpu, name: "bash", role: "gpu-process")

        XCTAssertEqual(
            ChromiumHelperFilter.tapSelection(pids, includeRenderers: true),
            .init(kept: [getpid(), audio, renderer], dropped: [leftOutGPU], keptRenderers: [renderer]),
            "with the opt-in the renderer must stay beside the audio service",
        )
        XCTAssertEqual(
            ChromiumHelperFilter.tapSelection(pids),
            .init(kept: [getpid(), audio], dropped: [leftOutRenderer, leftOutGPU]),
            "without it the renderer goes like any other helper, and what goes is handed on for the probes",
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
