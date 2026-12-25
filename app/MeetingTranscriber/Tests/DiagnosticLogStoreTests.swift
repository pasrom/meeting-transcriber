@testable import AudioTapLib
@testable import Core
import Darwin
@testable import MeetingTranscriber
import os.log
import XCTest

final class DiagnosticLogStoreTests: XCTestCase {
    func testRecordKeepsTheLineInMemory() {
        let store = DiagnosticLogStore()
        let since = Date().addingTimeInterval(-1)
        store.record(
            level: "error",
            subsystem: AppPaths.logSubsystem,
            category: "DiagnosticLogStoreTests",
            message: "memory-line",
        )

        let entries = store.snapshot(since: since)
        XCTAssertEqual(entries.map(\.message), ["memory-line"])
        XCTAssertEqual(entries.first?.level, "error")
        XCTAssertEqual(entries.first?.category, "DiagnosticLogStoreTests")
    }

    func testSnapshotDropsEntriesBeforeSince() {
        let store = DiagnosticLogStore()
        let old = Date().addingTimeInterval(-120)
        let recent = Date()
        store.record(
            level: "info", subsystem: AppPaths.logSubsystem, category: "t",
            message: "old", date: old,
        )
        store.record(
            level: "info", subsystem: AppPaths.logSubsystem, category: "t",
            message: "recent", date: recent,
        )

        XCTAssertEqual(store.snapshot(since: recent.addingTimeInterval(-1)).map(\.message), ["recent"])
    }

    func testMemoryDropsTheOlderHalfOnceItReachesTwiceCapacity() {
        let store = DiagnosticLogStore()
        let since = Date().addingTimeInterval(-1)
        let cap = DiagnosticLogStore.memoryCapacity
        for i in 0 ..< (2 * cap) {
            store.record(
                level: "info", subsystem: AppPaths.logSubsystem, category: "t",
                message: "line-\(i)",
            )
        }

        let entries = store.snapshot(since: since)
        XCTAssertEqual(entries.count, cap)
        XCTAssertEqual(entries.first?.message, "line-\(cap)")
        XCTAssertEqual(entries.last?.message, "line-\(2 * cap - 1)")
    }

    func testStartWritingFlushesLinesRecordedBeforeTheFileOpened() throws {
        let tmp = try makeTempDirectory(prefix: "DiagnosticLogStore")
        let store = DiagnosticLogStore()
        store.record(
            level: "notice", subsystem: AppPaths.logSubsystem, category: "t",
            message: "before-open",
        )

        try store.startWriting(to: tmp)
        defer { store.stopWriting() }

        let file = tmp.appendingPathComponent(PersistentDiagnosticLog.logFileName(for: Date()))
        let text = try String(contentsOf: file)
        XCTAssertTrue(text.contains("before-open"), text)
        XCTAssertNotNil(DiagnosticExporter.parseLineDate(text.split(separator: "\n").first ?? ""))
    }

    func testAppLoggerRecordsPrivateMarkerWithoutTheSecret() {
        let store = DiagnosticLogStore()
        let logger = Logger(
            subsystem: AppPaths.logSubsystem, category: "DiagnosticLogStoreTests", store: store,
        )
        logger.error("visible <private>")

        XCTAssertEqual(store.snapshot(since: .distantPast).map(\.message), ["visible <private>"])
    }

    func testUnannotatedStringIsPrivateAndPublicStringStaysVisible() {
        let store = DiagnosticLogStore()
        let logger = Logger(
            subsystem: AppPaths.logSubsystem, category: "DiagnosticLogStoreTests", store: store,
        )
        let secret = "meeting-title-secret"
        let shown = "public-channel"
        logger.info("title=\(secret) channel=\(shown, privacy: .public) hidden=\(secret, privacy: .private) count=\(3)")

        XCTAssertEqual(
            store.snapshot(since: .distantPast).map(\.message),
            ["title=<private> channel=public-channel hidden=<private> count=3"],
        )
    }

    func testPublicFloatFormatKeepsTheRequestedPrecision() {
        let message = DiagnosticLogMessage(
            "gain=\(1.26, format: .fixed(precision: 1), privacy: .public)",
        )
        XCTAssertEqual(message.text, "gain=1.3")
        let twoDecimals = DiagnosticLogMessage(
            "gain=\(1.26, format: .fixed(precision: 2), privacy: .public)",
        )
        XCTAssertEqual(twoDecimals.text, "gain=1.26")
    }

    func testSensitiveAndPrivateValuesAreHidden() {
        let message = DiagnosticLogMessage(
            "secret=\("token", privacy: .sensitive) hidden=\("token", privacy: .private)",
        )
        XCTAssertEqual(message.text, "secret=<private> hidden=<private>")
    }

    func testDebugLinesStayInMemoryAndAreNotWrittenToDisk() throws {
        let tmp = try makeTempDirectory(prefix: "DiagnosticLogStoreDebug")
        let store = DiagnosticLogStore()
        try store.startWriting(to: tmp)
        defer { store.stopWriting() }

        store.record(
            level: "debug", subsystem: AppPaths.logSubsystem, category: "t",
            message: "debug-only-line",
        )
        store.record(
            level: "info", subsystem: AppPaths.logSubsystem, category: "t",
            message: "info-line",
        )
        store.flush()

        XCTAssertEqual(
            store.snapshot(since: .distantPast).map(\.message),
            ["debug-only-line", "info-line"],
        )
        let file = tmp.appendingPathComponent(PersistentDiagnosticLog.logFileName(for: Date()))
        let text = try String(contentsOf: file)
        XCTAssertFalse(text.contains("debug-only-line"), text)
        XCTAssertTrue(text.contains("info-line"), text)
    }

    func testStartupReplayWritesEachLineToItsOwnDay() throws {
        let tmp = try makeTempDirectory(prefix: "DiagnosticLogStoreReplay")
        let store = DiagnosticLogStore()
        let yesterday = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-05-04T23:50:00Z"))
        let later = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-05-05T00:10:00Z"))
        store.record(
            level: "info", subsystem: AppPaths.logSubsystem, category: "t",
            message: "before-midnight", date: yesterday,
        )
        store.record(
            level: "info", subsystem: AppPaths.logSubsystem, category: "t",
            message: "after-midnight", date: later,
        )

        try store.startWriting(to: tmp)
        defer { store.stopWriting() }

        let day1 = try String(contentsOf: tmp.appendingPathComponent("diagnostics-2026-05-04.log"))
        let day2 = try String(contentsOf: tmp.appendingPathComponent("diagnostics-2026-05-05.log"))
        XCTAssertTrue(day1.contains("before-midnight"), day1)
        XCTAssertFalse(day1.contains("after-midnight"), day1)
        XCTAssertTrue(day2.contains("after-midnight"), day2)
        XCTAssertFalse(day2.contains("before-midnight"), day2)
    }

    func testConcurrentRecordsAreAllPresentAfterFlush() throws {
        let tmp = try makeTempDirectory(prefix: "DiagnosticLogStoreConcurrent")
        let store = DiagnosticLogStore()
        try store.startWriting(to: tmp)
        defer { store.stopWriting() }

        let group = DispatchGroup()
        let workers = 8
        let perWorker = 40
        for worker in 0 ..< workers {
            group.enter()
            DispatchQueue.global().async {
                for index in 0 ..< perWorker {
                    store.record(
                        level: "info", subsystem: AppPaths.logSubsystem, category: "t",
                        message: "w\(worker)-\(index)",
                    )
                }
                group.leave()
            }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 10), .success)
        store.flush()

        let memory = Set(store.snapshot(since: .distantPast).map(\.message))
        XCTAssertEqual(memory.count, workers * perWorker)
        let file = tmp.appendingPathComponent(PersistentDiagnosticLog.logFileName(for: Date()))
        let text = try String(contentsOf: file)
        for worker in 0 ..< workers {
            for index in 0 ..< perWorker {
                XCTAssertTrue(text.contains("w\(worker)-\(index)"), "missing w\(worker)-\(index)")
            }
        }
    }

    func testAudioTapLogSinkDeliversIntoTheDiagnosticStore() {
        let store = DiagnosticLogStore()
        AudioTapLogSink.install { record in
            store.record(
                level: record.level,
                subsystem: record.subsystem,
                category: record.category,
                message: record.message,
                date: record.date,
            )
        }
        defer { AudioTapLogSink.install(nil) }

        let marker = "tap-sink-\(UUID().uuidString)"
        AudioTapLib.Logger(subsystem: "com.meetingtranscriber.audiotap", category: "DiagnosticLogStoreTests")
            .info("tap \(marker, privacy: .public) secret=\("hidden-title")")

        XCTAssertEqual(
            store.snapshot(since: .distantPast).map(\.message),
            ["tap \(marker) secret=<private>"],
        )
    }

    func testStartWritingCreatesOwnerOnlyLogFile() throws {
        let tmp = try makeTempDirectory(prefix: "DiagnosticLogStorePerms")
        let store = DiagnosticLogStore()
        try store.startWriting(to: tmp)
        defer { store.stopWriting() }

        let file = tmp.appendingPathComponent(PersistentDiagnosticLog.logFileName(for: Date()))
        let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
        let perms = try XCTUnwrap(attrs[.posixPermissions] as? Int)
        XCTAssertEqual(perms & 0o777, FileManager.ownerOnlyPermissions)
    }

    func testExistingLogFileIsRestrictedToOwner() throws {
        let tmp = try makeTempDirectory(prefix: "DiagnosticLogStoreExistingPerms")
        let file = tmp.appendingPathComponent(PersistentDiagnosticLog.logFileName(for: Date()))
        XCTAssertTrue(FileManager.default.createFile(atPath: file.path, contents: Data("old\n".utf8)))
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o644], ofItemAtPath: file.path,
        )

        let store = DiagnosticLogStore()
        try store.startWriting(to: tmp)
        defer { store.stopWriting() }

        let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
        let perms = try XCTUnwrap(attrs[.posixPermissions] as? Int)
        XCTAssertEqual(perms & 0o777, FileManager.ownerOnlyPermissions)
        XCTAssertTrue(try String(contentsOf: file).contains("old"))
    }

    func testAppendDoesNotOverwriteBytesAnotherWriterAdded() throws {
        let tmp = try makeTempDirectory(prefix: "DiagnosticLogStoreAppend")
        let store = DiagnosticLogStore()
        try store.startWriting(to: tmp)
        defer { store.stopWriting() }

        store.record(
            level: "info", subsystem: AppPaths.logSubsystem, category: "t",
            message: "first-line",
        )
        store.flush()

        let file = tmp.appendingPathComponent(PersistentDiagnosticLog.logFileName(for: Date()))
        let fd = open(file.path, O_WRONLY | O_APPEND)
        XCTAssertGreaterThanOrEqual(fd, 0)
        let extra = Data("external-append\n".utf8)
        extra.withUnsafeBytes { buffer in
            XCTAssertEqual(write(fd, buffer.baseAddress, buffer.count), buffer.count)
        }
        close(fd)

        store.record(
            level: "info", subsystem: AppPaths.logSubsystem, category: "t",
            message: "second-line",
        )
        store.flush()

        let text = try String(contentsOf: file)
        XCTAssertTrue(text.contains("first-line"), text)
        XCTAssertTrue(text.contains("external-append"), text)
        XCTAssertTrue(text.contains("second-line"), text)
        let first = try XCTUnwrap(text.range(of: "first-line"))
        let external = try XCTUnwrap(text.range(of: "external-append"))
        let second = try XCTUnwrap(text.range(of: "second-line"))
        XCTAssertLessThan(first.lowerBound, external.lowerBound)
        XCTAssertLessThan(external.lowerBound, second.lowerBound)
    }

    func testFixedFloatFormatWithoutPrecisionUsesSixDecimals() {
        let value: Float = 1.25
        let message = DiagnosticLogMessage(
            "gain=\(value, format: .fixed, privacy: .public)",
        )
        XCTAssertEqual(message.text, "gain=1.250000")
    }

    func testPreRenderedLineKeepsItsText() {
        let rendered = "already-rendered-line"
        XCTAssertEqual(DiagnosticLogMessage(rendered).text, rendered)
    }

    func testSecondStartWritingKeepsTheFirstDirectory() throws {
        let now = try fixedLogDate()
        let first = try makeTempDirectory(prefix: "DiagnosticLogStoreFirstStart")
        let second = try makeTempDirectory(prefix: "DiagnosticLogStoreSecondStart")
        let clock = MutableClock(now: now)
        let store = DiagnosticLogStore(now: clock.current)
        try store.startWriting(to: first)
        defer { store.stopWriting() }

        try store.startWriting(to: second)
        store.record(
            level: "info", subsystem: AppPaths.logSubsystem, category: "t",
            message: "after-second-start",
        )
        store.flush()

        let firstFile = first.appendingPathComponent(PersistentDiagnosticLog.logFileName(for: now))
        let secondFile = second.appendingPathComponent(PersistentDiagnosticLog.logFileName(for: now))
        XCTAssertTrue(try String(contentsOf: firstFile).contains("after-second-start"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: secondFile.path))
    }

    func testStartWritingThrowsWhenTheLogPathCannotBeOpened() throws {
        let now = try fixedLogDate()
        let blocked = try makeTempDirectory(prefix: "DiagnosticLogStoreBlockedOpen")
        let logPath = blocked.appendingPathComponent(PersistentDiagnosticLog.logFileName(for: now))
        try FileManager.default.createDirectory(at: logPath, withIntermediateDirectories: true)

        let clock = MutableClock(now: now)
        let store = DiagnosticLogStore(now: clock.current)
        XCTAssertThrowsError(try store.startWriting(to: blocked))

        let recovered = try makeTempDirectory(prefix: "DiagnosticLogStoreRecoveredOpen")
        try store.startWriting(to: recovered)
        defer { store.stopWriting() }
        store.record(
            level: "info", subsystem: AppPaths.logSubsystem, category: "t",
            message: "after-failed-start",
        )
        store.flush()

        let text = try String(
            contentsOf: recovered.appendingPathComponent(PersistentDiagnosticLog.logFileName(for: now)),
        )
        XCTAssertTrue(text.contains("after-failed-start"), text)
    }

    func testOpenFailureOnANewDayKeepsWritingToThePreviousFile() throws {
        let tmp = try makeTempDirectory(prefix: "DiagnosticLogStoreOpenRotateFail")
        let day1 = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-05-04T23:50:00Z"))
        let day2 = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-05-05T00:10:00Z"))
        let clock = MutableClock(now: day1)
        let store = DiagnosticLogStore(now: clock.current)
        try store.startWriting(to: tmp)
        defer { store.stopWriting() }

        store.record(
            level: "info", subsystem: AppPaths.logSubsystem, category: "t",
            message: "before-midnight", date: day1,
        )
        store.flush()

        let nextDayFile = tmp.appendingPathComponent("diagnostics-2026-05-05.log")
        try FileManager.default.createDirectory(at: nextDayFile, withIntermediateDirectories: true)
        clock.now = day2
        store.record(
            level: "info", subsystem: AppPaths.logSubsystem, category: "t",
            message: "after-failed-open", date: day2,
        )
        store.flush()

        let day1Text = try String(contentsOf: tmp.appendingPathComponent("diagnostics-2026-05-04.log"))
        XCTAssertTrue(day1Text.contains("before-midnight"), day1Text)
        XCTAssertTrue(day1Text.contains("after-failed-open"), day1Text)
        XCTAssertEqual(store.snapshot(since: .distantPast).map(\.message), ["before-midnight", "after-failed-open"])
    }

    func testWriteFailureDoesNotDropTheInMemoryLine() throws {
        let now = try fixedLogDate()
        let tmp = try makeTempDirectory(prefix: "DiagnosticLogStoreWriteFail")
        let fifo = tmp.appendingPathComponent(PersistentDiagnosticLog.logFileName(for: now))
        XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)

        // Open the reader first so startWriting can open the FIFO write end
        // without a background thread or a blocking wait.
        let reader = open(fifo.path, O_RDONLY | O_NONBLOCK)
        XCTAssertGreaterThanOrEqual(reader, 0)

        let previous = signal(SIGPIPE, SIG_IGN)
        defer { signal(SIGPIPE, previous) }

        let clock = MutableClock(now: now)
        let store = DiagnosticLogStore(now: clock.current)
        try store.startWriting(to: tmp)
        defer { store.stopWriting() }
        close(reader)

        store.record(
            level: "info", subsystem: AppPaths.logSubsystem, category: "t",
            message: "after-broken-pipe",
        )
        store.flush()
        store.record(
            level: "info", subsystem: AppPaths.logSubsystem, category: "t",
            message: "after-second-write",
        )
        store.flush()

        XCTAssertEqual(
            store.snapshot(since: .distantPast).map(\.message),
            ["after-broken-pipe", "after-second-write"],
        )
        // A failed FIFO write leaves no bytes behind. The store logs the
        // failure to os.Logger, which this test cannot read back.
        let verify = open(fifo.path, O_RDONLY | O_NONBLOCK)
        XCTAssertGreaterThanOrEqual(verify, 0)
        defer { close(verify) }
        var buffer = [UInt8](repeating: 0, count: 256)
        let readCount = read(verify, &buffer, buffer.count)
        XCTAssertTrue(readCount <= 0, "a failed write should leave the FIFO empty")
    }

    func testChmodFailureStillLeavesTheWriterUsable() throws {
        try XCTSkipIf(geteuid() == 0, "root can fchmod /dev/null, so the chmod failure path would not run")
        let now = try fixedLogDate()
        let tmp = try makeTempDirectory(prefix: "DiagnosticLogStoreChmodFail")
        let logFile = tmp.appendingPathComponent(PersistentDiagnosticLog.logFileName(for: now))
        try FileManager.default.createSymbolicLink(atPath: logFile.path, withDestinationPath: "/dev/null")

        let clock = MutableClock(now: now)
        let store = DiagnosticLogStore(now: clock.current)
        try store.startWriting(to: tmp)
        defer { store.stopWriting() }

        store.record(
            level: "info", subsystem: AppPaths.logSubsystem, category: "t",
            message: "after-chmod-failure",
        )
        store.flush()
        store.record(
            level: "info", subsystem: AppPaths.logSubsystem, category: "t",
            message: "after-second-chmod-line",
        )
        store.flush()

        XCTAssertEqual(
            store.snapshot(since: .distantPast).map(\.message),
            ["after-chmod-failure", "after-second-chmod-line"],
        )
        // fchmod on /dev/null fails with EPERM for a non-root user. The
        // store logs that to os.Logger; there is no public hook for the
        // failure line. A later record still lands in memory.
    }

    func testPosixErrnoUsesThePOSIXCodeAndFallsBackForOtherErrors() {
        let store = DiagnosticLogStore()
        XCTAssertEqual(store.posixErrno(from: POSIXError(.EACCES)), String(POSIXError.EACCES.rawValue))

        let other = NSError(domain: "DiagnosticLogStoreTests", code: 7)
        XCTAssertEqual(store.posixErrno(from: other), DiagnosticExporter.errorCode(other))
    }

    private func fixedLogDate() throws -> Date {
        try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-05-04T12:00:00Z"))
    }
}

/// Mutable clock for the day-rotation failure path. Tests mutate `now`
/// between records; the store reads it from the writer queue.
private final class MutableClock: @unchecked Sendable {
    var now: Date

    init(now: Date) {
        self.now = now
    }

    func current() -> Date {
        now
    }
}
