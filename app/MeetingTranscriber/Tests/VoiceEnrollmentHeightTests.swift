import AppKit
@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline
@testable import SpeechProcessing
import SwiftUI
import XCTest

/// The enrollment sheet hangs from the Known Voices sheet, and macOS keeps a
/// sheet within the window it hangs from, so it can get no more than its
/// minimum height however many speakers were found.
@MainActor
final class VoiceEnrollmentHeightTests: XCTestCase {
    /// The room above the speaker list (titles) and below it (re-run row,
    /// Skip and Confirm) is what the content needs there, and must be the same
    /// at the minimum size as at the ideal one. It was cut off at both ends,
    /// so with three speakers Confirm was out of reach.
    func testTheMinimumSizeCutsOffNothingButTheSpeakerList() throws {
        for count in [1, 3, 8] {
            let view = try makeView(speakerCount: count)
            let ideal = NSHostingView(rootView: view).fittingSize
            let minimum = NSHostingController(rootView: view).sizeThatFits(in: .zero)

            let roomy = try roomAroundTheList(view, size: ideal)
            let tight = try roomAroundTheList(view, size: CGSize(width: ideal.width, height: minimum.height))

            XCTAssertEqual(tight.above, roomy.above, accuracy: 1, "\(count) speakers: cut off at the top")
            XCTAssertEqual(tight.below, roomy.below, accuracy: 1, "\(count) speakers: cut off at the bottom")
        }
    }

    private func roomAroundTheList(_ view: some View, size: CGSize) throws -> (above: CGFloat, below: CGFloat) {
        let host = NSHostingView(rootView: view)
        host.frame = CGRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        let list = try XCTUnwrap(firstScrollView(in: host), "test premise: the speaker list is an NSScrollView")
        let frame = list.convert(list.bounds, to: host)
        let above = host.isFlipped ? frame.minY : size.height - frame.maxY
        return (above, size.height - frame.height - above)
    }

    private func firstScrollView(in view: NSView) -> NSScrollView? {
        if let scrollView = view as? NSScrollView { return scrollView }
        return view.subviews.lazy.compactMap { self.firstScrollView(in: $0) }.first
    }

    private func makeView(speakerCount: Int) throws -> VoiceEnrollmentView {
        let dir = try makeTempDirectory(prefix: "VoiceEnrollmentHeightTests")
        let labels = (0 ..< speakerCount).map { "SPEAKER_0\($0)" }
        let diarization = DiarizationResult(
            segments: labels.enumerated().map { .init(start: Double($0) * 5, end: Double($0) * 5 + 5, speaker: $1) },
            speakingTimes: Dictionary(uniqueKeysWithValues: labels.map { ($0, 5) }),
            autoNames: [:], embeddings: nil,
        )
        let matcher = SpeakerMatcher(dbPath: dir.appendingPathComponent("speakers.json"))
        let payload = VoiceEnrollmentLogic.buildNamingPayload(
            url: dir.appendingPathComponent("voice.wav"), diarization: diarization, matcher: matcher,
        )
        return VoiceEnrollmentView(
            matcher: matcher, diarizerFactory: { MockDiarization() }, onClose: {}, initialStage: .naming(payload),
        )
    }
}
