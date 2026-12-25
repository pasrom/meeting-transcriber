@testable import Audio
import AudioTapLib
@testable import MeetingTranscriber
import XCTest

/// Unit tests for `DualSourceRecorder.resolveTapPIDs` — the PID-set decision for
/// which processes to tap under a meeting-matched root PID. The injected-closure
/// overload exercises the fallback / passthrough / root-prepend branches and the
/// widen-then-select order without real running processes; the no-arg form
/// covers the real nil-bundle fallback.
@MainActor
final class DualSourceRecorderResolveTapPIDsTests: XCTestCase {
    private let bundle = URL(fileURLWithPath: "/Applications/Teams.app")

    /// `NSRunningApplication(processIdentifier:)` returns nil for a PID that
    /// isn't running — falls back to the single root PID rather than silently
    /// tapping nothing. The safety net for command-line tools, exited processes,
    /// or detection failures. This drives the real (non-injected) path.
    func testResolveTapPIDsFallsBackWhenBundleURLUnavailable() {
        // PID_MAX on macOS is 99999. Pick something deliberately past it.
        let bogusPID: pid_t = 999_999
        let pids = DualSourceRecorder.resolveTapPIDs(rootPID: bogusPID)
        XCTAssertEqual(pids, .init(kept: [bogusPID]))
    }

    func testResolveTapPIDsFallsBackToRootWhenNoBundleURL() {
        // nil bundle URL (command-line tool / exited process) → just the root.
        let pids = DualSourceRecorder.resolveTapPIDs(rootPID: 42, bundleURL: nil) { _ in [7, 8, 9] }
        XCTAssertEqual(pids.kept, [42], "no bundle URL must fall back to the root PID alone")
    }

    func testResolveTapPIDsFallsBackToRootWhenEnumerationEmpty() {
        // Bundle resolved but no PIDs found under it → the root alone, not [].
        let pids = DualSourceRecorder.resolveTapPIDs(rootPID: 42, bundleURL: bundle) { _ in [] }
        XCTAssertEqual(pids.kept, [42], "empty enumeration must fall back to the root PID, never an empty tap set")
    }

    func testResolveTapPIDsPassesEnumerationThroughWhenItAlreadyIncludesRoot() {
        // Enumeration already contains the root → use it verbatim (no reordering).
        let pids = DualSourceRecorder.resolveTapPIDs(rootPID: 42, bundleURL: bundle) { _ in [100, 42, 200] }
        XCTAssertEqual(pids.kept, [100, 42, 200], "when enumeration already includes the root, order is preserved as-is")
    }

    func testResolveTapPIDsPrependsRootWhenEnumerationMissesIt() {
        // Enumeration missed the root → prepend it. Order is load-bearing: the
        // root must come FIRST because the aggregate device's cosmetic name tag
        // is taken from the first PID (#84, Electron helper children).
        let pids = DualSourceRecorder.resolveTapPIDs(rootPID: 42, bundleURL: bundle) { _ in [100, 200] }
        XCTAssertEqual(pids.kept, [42, 100, 200], "the root must be prepended (first), not appended")
    }

    func testResolveTapPIDsSelectsAfterWidening() {
        // Issue #791: the bundle walk returns a Chromium browser's audio
        // service (200) and video-capture service (300); the responsibility
        // widening attributes both to the browser and would re-add 300 if the
        // selection had already removed it. Run in the right order, 300 is gone.
        let pids = DualSourceRecorder.resolveTapPIDs(
            rootPID: 42,
            bundleURL: bundle,
            enumerate: { _ in [42, 200] },
            widen: { Array(Set($0 + [300])).sorted() },
            select: { pids, _ in .init(kept: pids.filter { $0 != 300 }) },
        )
        XCTAssertEqual(pids.kept, [42, 200], "the helper selection must run on the widened set, not before it")
    }

    func testEnablesChromiumRendererCaptureForDiscordOnly() {
        let bundle = URL(fileURLWithPath: "/Applications/Discord.app")
        func selectedPIDs(_ bundleID: String) -> [pid_t] {
            DualSourceRecorder.resolveTapPIDs(
                rootPID: 42,
                bundleURL: bundle,
                bundleIdentifier: bundleID,
                enumerate: { _ in [42, 200, 300] },
                select: { pids, includeRenderers in .init(kept: includeRenderers ? pids : pids.filter { $0 != 300 }) },
            ).kept
        }

        XCTAssertEqual(selectedPIDs("com.hnc.Discord"), [42, 200, 300])
        XCTAssertEqual(selectedPIDs("com.google.Chrome"), [42, 200])
        // Only the stable build is supported: PTB and Canary have bundle IDs
        // of their own and do not get the opt-in.
        XCTAssertEqual(selectedPIDs("com.hnc.DiscordPTB"), [42, 200])
        XCTAssertEqual(selectedPIDs("com.hnc.DiscordCanary"), [42, 200])
    }

    /// Phone and FaceTime do not carry their own call audio, so their
    /// selection names the daemon that does (issue #1148), next to the
    /// bundle-derived set and not instead of it. Nobody else's does: the
    /// daemon could be on a call that has nothing to do with the recording.
    func testOnlyPhoneAndFaceTimeNameTheDaemonThatCarriesTheirCalls() {
        func selection(_ bundleID: String?, bundle: URL? = URL(fileURLWithPath: "/Applications/App.app")) -> ChromiumHelperFilter.Selection {
            DualSourceRecorder.resolveTapPIDs(
                rootPID: 42, bundleURL: bundle, bundleIdentifier: bundleID,
            ) { _ in [42] }
        }

        let daemon = ["com.apple.avconferenced"]
        XCTAssertEqual(selection("com.apple.mobilephone"), .init(kept: [42], callAudioBundleIDs: daemon))
        XCTAssertEqual(selection("com.apple.FaceTime"), .init(kept: [42], callAudioBundleIDs: daemon))
        XCTAssertEqual(selection("com.apple.mobilephone", bundle: nil), .init(kept: [42], callAudioBundleIDs: daemon))
        XCTAssertEqual(selection("com.microsoft.teams2"), .init(kept: [42]))
        XCTAssertEqual(selection("com.apple.avconferenced"), .init(kept: [42]))
        XCTAssertEqual(selection(nil), .init(kept: [42]))
    }

    /// What the selection left out reaches the caller with what it kept:
    /// the capture reads those helpers in its silent-track probes (issue #1096).
    func testTheLeftOutHelpersComeBackWithTheTappedOnes() {
        let leftOut = DroppedHelper(pid: 300, name: "Helper", role: "gpu-process")
        let selection = DualSourceRecorder.resolveTapPIDs(
            rootPID: 42,
            bundleURL: bundle,
            enumerate: { _ in [42, 200, 300] },
            select: { pids, _ in .init(kept: pids.filter { $0 != 300 }, dropped: [leftOut]) },
        )
        XCTAssertEqual(selection, .init(kept: [42, 200], dropped: [leftOut]))
    }
}
