import AppKit
@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline
import SwiftUI
import XCTest

/// The naming window is sized to its content, so its width is whatever the
/// content reports as ideal. A chip row has no width to wrap at in that query
/// and reports every chip on one line; with a long participant list that
/// opened the window several screens wide.
@MainActor
final class SpeakerNamingWindowWidthTests: XCTestCase {
    private func makeData(participants: [String], isDualSource: Bool = false) -> PipelineQueue.SpeakerNamingData {
        PipelineQueue.SpeakerNamingData(
            jobID: UUID(),
            meetingTitle: "All hands",
            mapping: ["SPEAKER_0": "SPEAKER_0", "SPEAKER_1": "SPEAKER_1"],
            speakingTimes: ["SPEAKER_0": 10, "SPEAKER_1": 5],
            embeddings: [:],
            audioPath: nil,
            segments: [],
            participants: participants,
            isDualSource: isDualSource,
        )
    }

    private func namingView(
        participants: [String] = ["Ann", "Bob"], known: [String] = [],
        mode: DiarizerMode? = nil, isDualSource: Bool = false,
    ) -> SpeakerNamingView {
        SpeakerNamingView(
            data: makeData(participants: participants, isDualSource: isDualSource),
            knownSpeakerNames: known, currentDiarizerMode: mode, gracePeriod: 0,
        ) { _ in }
    }

    /// The width the window would open at: the hosted view's ideal size.
    private func idealWidth(_ view: some View) -> CGFloat {
        NSHostingView(rootView: view).fittingSize.width
    }

    func testManyParticipantsDoNotWidenTheWindowPastItsMaximum() {
        let participants = (1 ... 60).map { "Participant With A Long Name \($0)" }
        XCTAssertLessThanOrEqual(idealWidth(namingView(participants: participants)), SpeakerNamingView.maxWidth)
    }

    func testManyKnownNamesDoNotWidenTheWindowPastItsMaximum() {
        let known = (1 ... 60).map { "Known Colleague Number \($0)" }
        XCTAssertLessThanOrEqual(idealWidth(namingView(participants: [], known: known)), SpeakerNamingView.maxWidth)
    }

    /// The pending-meeting picker sits above the dialog, outside its width
    /// bounds, so it has to stay narrow by itself: as a segmented control it
    /// was as wide as all the waiting meetings' titles together.
    func testManyWaitingMeetingsDoNotWidenTheWindowPastItsMaximum() {
        let titles = (1 ... 15).map { "Weekly project sync with the whole team, part \($0)" }
        XCTAssertLessThanOrEqual(windowWidth(waitingMeetings: titles), SpeakerNamingView.maxWidth)
    }

    /// A menu sizes to its widest item, and titles have no length limit: an
    /// import takes the file's basename, a sidecar its `title`.
    func testOneVeryLongMeetingTitleDoesNotWidenTheWindowPastItsMaximum() {
        let long = String(repeating: "Quarterly planning review across all regional teams ", count: 6)
        XCTAssertLessThanOrEqual(windowWidth(waitingMeetings: [long, "Standup"]), SpeakerNamingView.maxWidth)
    }

    /// The naming window's content as `MeetingTranscriberApp` lays it out: the
    /// job picker above the dialog.
    private func windowWidth(waitingMeetings titles: [String]) -> CGFloat {
        let jobs = titles.map { title in
            PipelineJob(meetingTitle: title, appName: "Teams", mixPath: nil, appPath: nil, micPath: nil, micDelay: 0)
        }
        let content = VStack(spacing: 0) {
            NamingJobPicker(jobs: jobs, selection: .constant(jobs[0].id))
                .padding(.horizontal)
                .padding(.top, 8)
            namingView()
        }
        return NSHostingView(rootView: content).fittingSize.width
    }

    /// A short list still opens at the usual width rather than collapsing.
    func testAFewParticipantsKeepTheMinimumWidth() {
        XCTAssertGreaterThanOrEqual(idealWidth(namingView()), SpeakerNamingView.minWidth)
    }

    /// Issue #1056: the window could be narrower than its re-run row. With the
    /// mode picker shown, the row ("Wrong count?", the picker, the stepper and
    /// Re-run) is about 519 pt wide, so the dialog needs 551 pt with its 16 pt
    /// padding on each side, yet the window's minimum was the 400 pt floor. At
    /// that width the row was squeezed: "Wrong count?" read "W...", the stepper
    /// lost its "N speakers" label and Re-run read "R". The window takes its
    /// minimum from the content (`.windowResizability(.contentSize)`), so the
    /// content's minimum has to reach the row's width. The test reads that
    /// minimum as the width the content answers when offered no width at all.
    ///
    /// The row's width is read as the ideal width of the same dialog in
    /// Offline mode, which shows no cap hint: with two speakers and a short
    /// title the row is then the widest thing in it, so that width is the
    /// row's plus the dialog's padding (`widthWithWholeRow`). The row is the
    /// same in every mode, so every mode is held to that width. A single-source job
    /// measures the same in all three; the dual-source cases are there because
    /// their longer hint makes the ideal wider than the row (see below).
    func testTheWindowCannotBeNarrowerThanTheRerunRow() {
        for isDualSource in [false, true] {
            let widthWithWholeRow = idealWidth(namingView(mode: .offline, isDualSource: isDualSource))
            // Guards the fixture: if the row ever fits the floor by itself,
            // this test no longer says anything about it.
            XCTAssertGreaterThan(widthWithWholeRow, SpeakerNamingView.minWidth, "the row no longer outgrows the floor")
            for mode in [DiarizerMode.sortformer, .offline, .nemotron] {
                XCTAssertGreaterThanOrEqual(
                    minimumWidth(namingView(mode: mode, isDualSource: isDualSource)),
                    widthWithWholeRow - Self.roundingSlack,
                    "\(mode), dual source \(isDualSource): the window can shrink below the re-run row",
                )
            }
        }
    }

    /// The cap hint under the row is text, and text wraps: in a dual-source
    /// Sortformer job its one-line width is wider than the row, and it must
    /// wrap at the row's width rather than raise the window's minimum to its
    /// own one-line width.
    func testALongCapHintWrapsInsteadOfRaisingTheMinimum() {
        let widthWithWholeRow = idealWidth(namingView(mode: .offline, isDualSource: true))
        let view = namingView(mode: .sortformer, isDualSource: true)
        let hintOnOneLine = idealWidth(view)
        // Guards the fixture: the hint has to be wider than the row on one
        // line, or this test says nothing about wrapping.
        XCTAssertGreaterThan(hintOnOneLine, widthWithWholeRow)
        XCTAssertEqual(minimumWidth(view), widthWithWholeRow, accuracy: Self.roundingSlack)
        // The width alone does not show the hint wrapped: a hint held to one
        // line and clipped would leave it the same. A wrapped hint takes more
        // lines, so the dialog is taller at its minimum width than at its ideal.
        XCTAssertGreaterThan(
            height(view, atWidth: widthWithWholeRow), height(view, atWidth: hintOnOneLine),
            "the hint does not wrap at the minimum width",
        )
    }

    /// The height the dialog asks for at a given width: its ideal height with
    /// the width fixed. A proposed height would not do: offered too little,
    /// the hint is clipped to one line; offered more, the `maxHeight` frame
    /// answers the proposal instead of what the content needs.
    private func height(_ view: some View, atWidth width: CGFloat) -> CGFloat {
        let held = view
            .frame(width: width)
            .fixedSize(horizontal: false, vertical: true)
        return NSHostingView(rootView: held).fittingSize.height
    }

    /// The ideal width comes from `fittingSize`, which an `NSView` may round to
    /// its backing pixels, and the minimum from `sizeThatFits`, which does not.
    /// The ideal cannot be read through `sizeThatFits` (a proposed width comes
    /// back clamped to the frame's bounds), so the comparisons allow a point
    /// of rounding. The defect they catch was a gap of 151 pt.
    private static let roundingSlack: CGFloat = 1

    private func minimumWidth(_ view: some View) -> CGFloat {
        NSHostingController(rootView: view)
            .sizeThatFits(in: CGSize(width: 0, height: CGFloat.greatestFiniteMagnitude)).width
    }
}
