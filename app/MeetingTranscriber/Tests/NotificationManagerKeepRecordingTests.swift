@testable import Core
@testable import MeetingTranscriber
import UserNotifications
import XCTest

/// The notification that offers to keep a long recording going.
@MainActor
final class NotificationManagerKeepRecordingTests: XCTestCase {
    private let scheduler = FakeNotificationScheduler()

    private func makeManager() -> NotificationManager {
        let manager = NotificationManager(scheduler: scheduler) { true }
        manager.setUp()
        return manager
    }

    /// The answer of the offer; empty while it is open, so an answer that gets
    /// lost fails the test instead of holding it up.
    private var answers: [Bool] = []

    private func offer(_ manager: NotificationManager) async throws -> (Task<Void, Never>, UNNotificationRequest) {
        let task = Task {
            await answers.append(manager.offerToKeepRecording(title: "Recording Stops Soon", body: "At 14:32."))
        }
        await waitFor(!scheduler.added.isEmpty, timeout: .seconds(5))
        return try (task, XCTUnwrap(scheduler.added.first))
    }

    private func waitForTheAnswer() async {
        await waitFor(!answers.isEmpty, timeout: .seconds(5))
    }

    private func respond(_ manager: NotificationManager, to request: UNNotificationRequest, _ action: String) {
        manager.handleResponse(
            identifier: request.identifier, categoryID: request.content.categoryIdentifier, actionIdentifier: action,
        )
    }

    func testTheCategoryOffersOneAction() {
        let category = NotificationManager.makeKeepRecordingCategory()
        XCTAssertEqual(category.actions.map(\.title), ["Keep Recording"])
        _ = makeManager()
        XCTAssertTrue(scheduler.categories.contains { $0.identifier == category.identifier })
    }

    func testAnOfferLeftByAQuitIsRemovedAtTheNextLaunch() async throws {
        let (_, posted) = try await offer(makeManager())
        let next = FakeNotificationScheduler()
        NotificationManager(scheduler: next) { true }.setUp()
        XCTAssertEqual(next.removedIdentifiers, [posted.identifier])
    }

    func testAYesThatCameBeforeTheOfferIsTakenBackCounts() async throws {
        let manager = makeManager()
        let (task, posted) = try await offer(manager)
        respond(manager, to: posted, NotificationManager.keepRecordingActionID)
        task.cancel()
        await waitForTheAnswer()
        XCTAssertEqual(answers, [true])
    }

    func testKeepRecordingIsAYesAndWithdrawsTheNotification() async throws {
        let manager = makeManager()
        let (_, posted) = try await offer(manager)
        XCTAssertEqual(posted.content.categoryIdentifier, NotificationManager.keepRecordingCategoryID)
        XCTAssertEqual(posted.content.interruptionLevel, .timeSensitive)

        // A click on the notification itself is no answer.
        respond(manager, to: posted, UNNotificationDefaultActionIdentifier)
        respond(manager, to: posted, NotificationManager.keepRecordingActionID)

        await waitForTheAnswer()
        XCTAssertEqual(answers, [true])
        XCTAssertEqual(scheduler.removedIdentifiers.count, 2, "once at launch, once now")
    }

    func testTakingTheOfferBackWithdrawsTheNotification() async throws {
        let manager = makeManager()
        let (task, _) = try await offer(manager)
        task.cancel()
        await waitForTheAnswer()
        XCTAssertEqual(answers, [false])
        XCTAssertEqual(scheduler.removedIdentifiers.count, 2, "once at launch, once now")
    }

    func testAnOfferTakenBackBeforeItIsPostedIsNotPosted() async {
        let manager = makeManager()
        let task = Task { await answers.append(manager.offerToKeepRecording(title: "T", body: "B")) }
        task.cancel()
        await waitForTheAnswer()
        XCTAssertEqual(answers, [false])
        XCTAssertTrue(scheduler.added.isEmpty)
    }

    func testAnAnswerToAConsentPromptDoesNotAnswerTheOffer() async throws {
        let manager = makeManager()
        let (_, posted) = try await offer(manager)
        XCTAssertFalse(manager.resolveBrowserConsent(granted: true))
        respond(manager, to: posted, NotificationManager.keepRecordingActionID)
        await waitForTheAnswer()
        XCTAssertEqual(answers, [true])
    }

    func testAConsentPromptIsStillAnsweredThroughTheSharedEntry() async throws {
        let manager = makeManager()
        let task = Task { await manager.askToRecord(title: "Record?", body: "B") }
        await waitFor(!scheduler.added.isEmpty, timeout: .seconds(5))
        try respond(manager, to: XCTUnwrap(scheduler.added.first), NotificationManager.recordActionID)
        let answer = await task.value
        XCTAssertEqual(answer, .granted)
    }
}
