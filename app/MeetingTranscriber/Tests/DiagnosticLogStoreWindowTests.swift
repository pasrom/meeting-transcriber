@testable import Core
@testable import MeetingTranscriber
import XCTest

final class DiagnosticLogStoreWindowTests: XCTestCase {
    func testMemoryDropsTheOlderHalfOnceItReachesTwiceCapacity() {
        let store = DiagnosticLogStore()
        let start = Date()
        let since = start.addingTimeInterval(-1)
        let cap = DiagnosticLogStore.memoryCapacity
        var newestDropped: Date?
        for i in 0 ..< (2 * cap) {
            let date = start.addingTimeInterval(Double(i) / 1000)
            if i == cap - 1 { newestDropped = date }
            store.record(
                level: "info", subsystem: AppPaths.logSubsystem, category: "t",
                message: "line-\(i)", date: date,
            )
        }

        let read = store.read(since: since)
        XCTAssertEqual(read.entries.count, cap)
        XCTAssertEqual(read.entries.first?.message, "line-\(cap)")
        XCTAssertEqual(read.entries.last?.message, "line-\(2 * cap - 1)")
        XCTAssertEqual(read.newestDroppedDate, newestDropped)
    }

    func testNewestDroppedDateIsNilUntilTheFirstDrop() {
        let store = DiagnosticLogStore()
        store.record(
            level: "info", subsystem: AppPaths.logSubsystem, category: "t",
            message: "kept",
        )
        XCTAssertNil(store.read(since: .distantPast).newestDroppedDate)
    }

    func testNewestDroppedDateKeepsTheLatestDroppedLineWhenDatesAreOutOfOrder() {
        let store = DiagnosticLogStore()
        let cap = DiagnosticLogStore.memoryCapacity
        let older = Date().addingTimeInterval(-120)
        let newer = Date().addingTimeInterval(-60)
        store.record(
            level: "info", subsystem: AppPaths.logSubsystem, category: "t",
            message: "later-date-dropped-first", date: newer,
        )
        for i in 1 ..< (2 * cap) {
            store.record(
                level: "info", subsystem: AppPaths.logSubsystem, category: "t",
                message: "line-\(i)", date: older.addingTimeInterval(Double(i) / 1000),
            )
        }

        XCTAssertEqual(store.read(since: .distantPast).newestDroppedDate, newer)
    }
}
