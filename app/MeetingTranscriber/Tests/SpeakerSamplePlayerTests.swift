@testable import MeetingTranscriber
import XCTest

/// The order in which samples finish loading is not the order of the clicks.
@MainActor
final class SpeakerSamplePlayerTests: XCTestCase {
    private var events: [String] = []

    /// Plays nothing: what a real one would do is noted under its data's text.
    private func makePlayer() -> SpeakerSamplePlayer {
        SpeakerSamplePlayer { [weak self] data in
            let name = String(bytes: data, encoding: .utf8) ?? "?"
            return .init(
                duration: 60,
                play: { self?.events.append("play \(name)") },
                stop: { self?.events.append("stop \(name)") },
            )
        }
    }

    /// Two quick clicks: the first voice, loaded last, would be heard while the
    /// user thinks it is the second.
    func testASampleThatLoadsSlowlyDoesNotReplaceALaterOne() async throws {
        let player = makePlayer()
        let first = DispatchSemaphore(value: 0)
        let firstIsLoaded = expectation(description: "the first sample is loaded")
        let isLoading = Flag()
        player.play("A") {
            isLoading.set()
            first.wait()
            defer { firstIsLoaded.fulfill() }
            return Data("A".utf8)
        }
        await waitFor(isLoading.isSet)
        player.play("B") { Data("B".utf8) }
        await waitFor(player.playingLabel == "B")

        first.signal()
        await fulfillment(of: [firstIsLoaded], timeout: 5)
        // The time a late start would take to show.
        try await Task.sleep(for: .milliseconds(200))

        XCTAssertEqual(events, ["play B"])
        XCTAssertEqual(player.playingLabel, "B")
        player.stop()
    }

    func testStoppingWhileItLoadsPlaysNothing() async throws {
        let player = makePlayer()
        let loading = DispatchSemaphore(value: 0)
        let isLoaded = expectation(description: "the sample is loaded")
        let isLoading = Flag()
        player.play("A") {
            isLoading.set()
            loading.wait()
            defer { isLoaded.fulfill() }
            return Data("A".utf8)
        }
        await waitFor(isLoading.isSet)

        player.stop()
        loading.signal()
        await fulfillment(of: [isLoaded], timeout: 5)
        try await Task.sleep(for: .milliseconds(200))

        XCTAssertEqual(events, [])
        XCTAssertNil(player.playingLabel)
    }

    func testASampleReplacedBeforeItsTurnIsNotRead() async {
        let player = makePlayer()
        let isRead = Flag()
        player.play("A") {
            isRead.set()
            return nil
        }
        player.play("B") { Data("B".utf8) }
        await waitFor(player.playingLabel == "B")

        XCTAssertFalse(isRead.isSet)
        player.stop()
    }

    func testTheNextSampleStopsTheOneBefore() async {
        let player = makePlayer()
        player.play("A") { Data("A".utf8) }
        await waitFor(player.playingLabel == "A")

        player.play("B") { Data("B".utf8) }
        await waitFor(player.playingLabel == "B")
        player.stop()

        XCTAssertEqual(events, ["play A", "stop A", "play B", "stop B"])
        XCTAssertNil(player.playingLabel)
    }
}
