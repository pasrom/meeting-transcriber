@testable import Core

// swiftlint:disable file_length
@testable import MeetingTranscriber
@testable import Pipeline
import ViewInspector
import XCTest

@MainActor
final class SpeakerNamingViewTests: XCTestCase { // swiftlint:disable:this type_body_length
    // MARK: - Helpers

    private func makeData(
        title: String = "Standup",
        mapping: [String: String] = ["SPEAKER_00": "SPEAKER_00"],
        speakingTimes: [String: TimeInterval] = ["SPEAKER_00": 60.0],
        isDualSource: Bool = false,
    ) -> PipelineQueue.SpeakerNamingData {
        PipelineQueue.SpeakerNamingData(
            jobID: UUID(),
            meetingTitle: title,
            mapping: mapping,
            speakingTimes: speakingTimes,
            embeddings: ["SPEAKER_00": [0.1, 0.2, 0.3]],
            audioPath: nil,
            segments: [],
            participants: [],
            isDualSource: isDualSource,
        )
    }

    // MARK: - Tests

    func testHeaderShowsMeetingTitle() throws {
        let sut = SpeakerNamingView(data: makeData(title: "Planning")) { _ in }
        let body = try sut.inspect()
        let texts = body.findAll(ViewType.Text.self)
        let found = texts.contains { (try? $0.string())?.contains("Planning") == true }
        XCTAssertTrue(found, "Meeting title 'Planning' not found in any Text view")
    }

    func testRendersAllSpeakerRows() throws {
        let sut = SpeakerNamingView(data: makeData(mapping: [
            "SPEAKER_00": "SPEAKER_00",
            "SPEAKER_01": "SPEAKER_01",
            "SPEAKER_02": "SPEAKER_02",
        ], speakingTimes: [
            "SPEAKER_00": 60, "SPEAKER_01": 30, "SPEAKER_02": 45,
        ])) { _ in }
        let body = try sut.inspect()
        let groups = body.findAll(ViewType.GroupBox.self)
        XCTAssertEqual(groups.count, 3)
    }

    func testShowsAutoNameWhenPresent() throws {
        let sut = SpeakerNamingView(data: makeData(mapping: ["SPEAKER_00": "Speaker A"])) { _ in }
        let body = try sut.inspect()
        XCTAssertNoThrow(try body.find(text: "Auto: Speaker A"))
    }

    func testShowsUnknownWhenNoAutoName() throws {
        let sut = SpeakerNamingView(data: makeData(mapping: ["SPEAKER_00": "SPEAKER_00"])) { _ in }
        let body = try sut.inspect()
        XCTAssertNoThrow(try body.find(text: "Unknown"))
    }

    func testConfirmAndSkipButtonsExist() throws {
        let sut = SpeakerNamingView(data: makeData()) { _ in }
        let body = try sut.inspect()
        XCTAssertNoThrow(try body.find(button: "Confirm"))
        XCTAssertNoThrow(try body.find(button: "Skip"))
    }

    // MARK: - Button taps

    func testSkipButtonCallsOnCompleteWithSkipped() throws {
        var result: PipelineQueue.SpeakerNamingResult?
        let sut = SpeakerNamingView(data: makeData(), gracePeriod: 0) { result = $0 }
        let body = try sut.inspect()
        try body.find(button: "Skip").tap()
        if case .skipped = result {
            // expected
        } else {
            XCTFail("Expected .skipped, got \(String(describing: result))")
        }
    }

    func testConfirmButtonCallsOnComplete() throws {
        var result: PipelineQueue.SpeakerNamingResult?
        let sut = SpeakerNamingView(data: makeData(), gracePeriod: 0) { result = $0 }
        let body = try sut.inspect()
        try body.find(button: "Confirm").tap()
        if case .confirmed = result {
            // expected
        } else {
            XCTFail("Expected .confirmed, got \(String(describing: result))")
        }
    }

    // MARK: - Speaker details

    func testShowsSpeakerLabel() throws {
        let sut = SpeakerNamingView(
            data: makeData(mapping: ["SPEAKER_02": "SPEAKER_02"], speakingTimes: ["SPEAKER_02": 120.0]),
        ) { _ in }
        let body = try sut.inspect()
        XCTAssertNoThrow(try body.find(text: "SPEAKER_02"))
    }

    func testShowsSpeakingTime() throws {
        let sut = SpeakerNamingView(data: makeData(
            mapping: ["SPEAKER_00": "SPEAKER_00"],
            speakingTimes: ["SPEAKER_00": 125.0],
        )) { _ in }
        let body = try sut.inspect()
        // formattedTime(125) = "2:05"
        let texts = body.findAll(ViewType.Text.self)
        let found = texts.contains { (try? $0.string())?.contains("2:05") == true }
        XCTAssertTrue(found, "Speaking time '2:05' should appear")
    }

    /// A mapped name that differs from the label is an auto name the dialog
    /// pre-fills; a label mapped to itself is unrecognised and gets none.
    /// Rows come in label order, not in speaking-time order (00, 02, 01 here).
    func testComputeSpeakersTreatsOnlyARealNameAsAutoName() {
        let data = makeData(
            mapping: ["SPEAKER_00": "Speaker I", "SPEAKER_01": "SPEAKER_01", "SPEAKER_02": "SPEAKER_02"],
            speakingTimes: ["SPEAKER_00": 60, "SPEAKER_01": 30, "SPEAKER_02": 45],
        )
        let speakers = SpeakerNamingView.computeSpeakers(from: data)
        XCTAssertEqual(speakers.map(\.label), ["SPEAKER_00", "SPEAKER_01", "SPEAKER_02"])
        XCTAssertEqual(speakers.map(\.autoName), ["Speaker I", nil, nil])
        XCTAssertEqual(speakers.map(\.speakingTime), [60, 30, 45])
    }

    // MARK: - Rerun

    func testRerunButtonExists() throws {
        let sut = SpeakerNamingView(data: makeData()) { _ in }
        let body = try sut.inspect()
        XCTAssertNoThrow(try body.find(button: "Re-run"))
    }

    /// Without a `currentDiarizerMode` (legacy and enrollment callers) Re-run
    /// fires the plain `.rerun(count)` shape those callers pattern-match on.
    func testRerunButtonCallsOnCompleteWithRerun() throws {
        var result: PipelineQueue.SpeakerNamingResult?
        let sut = SpeakerNamingView(data: makeData(), gracePeriod: 0) { result = $0 }
        let body = try sut.inspect()
        try body.find(button: "Re-run").tap()
        if case .rerun = result {
            // expected
        } else {
            XCTFail("Expected .rerun, got \(String(describing: result))")
        }
    }

    // MARK: - Multiple Speakers

    func testMultipleSpeakersRenderedInLabelOrder() throws {
        let data = makeData(
            mapping: [
                "SPEAKER_00": "SPEAKER_00",
                "SPEAKER_01": "Speaker B",
                "SPEAKER_02": "SPEAKER_02",
            ],
            speakingTimes: [
                "SPEAKER_00": 60, "SPEAKER_01": 30, "SPEAKER_02": 45,
            ],
        )
        let sut = SpeakerNamingView(data: data) { _ in }
        let body = try sut.inspect()
        // Each row shows its label as one of its texts. Speaking time orders
        // them 00, 02, 01, so a row order taken from it (or from the
        // dictionary) would not read back as the sorted labels.
        let labels = body.findAll(ViewType.GroupBox.self).map { row in
            row.findAll(ViewType.Text.self)
                .compactMap { try? $0.string() }
                .first { $0.hasPrefix("SPEAKER_") }
        }
        XCTAssertEqual(labels, ["SPEAKER_00", "SPEAKER_01", "SPEAKER_02"])
    }

    // MARK: - Pure Function: buildSpeakerMapping

    func testBuildMappingWithUserNames() {
        let speakers: [(label: String, autoName: String?, speakingTime: Double)] = [
            (label: "SPEAKER_00", autoName: nil, speakingTime: 60),
            (label: "SPEAKER_01", autoName: nil, speakingTime: 30),
        ]
        let names = ["SPEAKER_00": "Alice", "SPEAKER_01": "Speaker C"]
        let mapping = SpeakerNamingView.buildSpeakerMapping(speakers: speakers, names: names)
        XCTAssertEqual(mapping, ["SPEAKER_00": "Alice", "SPEAKER_01": "Speaker C"])
    }

    func testBuildMappingSkipsEmptyNames() {
        let speakers: [(label: String, autoName: String?, speakingTime: Double)] = [
            (label: "SPEAKER_00", autoName: nil, speakingTime: 60),
            (label: "SPEAKER_01", autoName: nil, speakingTime: 30),
        ]
        let names = ["SPEAKER_00": "Alice", "SPEAKER_01": ""]
        let mapping = SpeakerNamingView.buildSpeakerMapping(speakers: speakers, names: names)
        XCTAssertEqual(mapping, ["SPEAKER_00": "Alice"])
    }

    func testBuildMappingSkipsWhitespaceOnlyNames() {
        let speakers: [(label: String, autoName: String?, speakingTime: Double)] = [
            (label: "SPEAKER_00", autoName: nil, speakingTime: 60),
        ]
        let names = ["SPEAKER_00": "   "]
        let mapping = SpeakerNamingView.buildSpeakerMapping(speakers: speakers, names: names)
        XCTAssertTrue(mapping.isEmpty)
    }

    func testBuildMappingSkipsSpeakersWithoutAnEntry() {
        let speakers: [(label: String, autoName: String?, speakingTime: Double)] = [
            (label: "SPEAKER_00", autoName: nil, speakingTime: 60),
            (label: "SPEAKER_01", autoName: nil, speakingTime: 30),
            (label: "SPEAKER_02", autoName: nil, speakingTime: 20),
        ]
        let names = ["SPEAKER_00": "Alice"]
        let mapping = SpeakerNamingView.buildSpeakerMapping(speakers: speakers, names: names)
        XCTAssertEqual(mapping, ["SPEAKER_00": "Alice"])
    }

    /// An emptied field that had a suggestion declines it: the label mapped to
    /// itself, since a label left out keeps its suggestion. Both tracks' labels.
    func testBuildMappingDeclinesAnEmptiedSuggestion() {
        let speakers: [(label: String, autoName: String?, speakingTime: Double)] = [
            (label: "M_SPEAKER_0", autoName: "Speaker A", speakingTime: 60),
            (label: "R_SPEAKER_0", autoName: "Speaker B", speakingTime: 30),
            (label: "R_SPEAKER_1", autoName: "Speaker C", speakingTime: 20),
        ]
        let names = ["M_SPEAKER_0": "", "R_SPEAKER_0": "  ", "R_SPEAKER_1": "Speaker C"]
        let mapping = SpeakerNamingView.buildSpeakerMapping(speakers: speakers, names: names)
        XCTAssertEqual(mapping, [
            "M_SPEAKER_0": "M_SPEAKER_0", "R_SPEAKER_0": "R_SPEAKER_0", "R_SPEAKER_1": "Speaker C",
        ])
    }

    /// Without an entry the user has emptied nothing, so nothing is declined.
    func testBuildMappingKeepsASuggestionWithoutAnEntry() {
        let speakers: [(label: String, autoName: String?, speakingTime: Double)] = [
            (label: "SPEAKER_00", autoName: "Speaker A", speakingTime: 60),
        ]
        XCTAssertTrue(SpeakerNamingView.buildSpeakerMapping(speakers: speakers, names: [:]).isEmpty)
    }

    /// An entry for a label that is not among the speakers must not leak into
    /// the mapping: the dictionary can outlive a row (a Re-run that dropped a
    /// speaker) and only the current speakers may be named.
    func testBuildMappingIgnoresEntriesForAbsentSpeakers() {
        let speakers: [(label: String, autoName: String?, speakingTime: Double)] = [
            (label: "SPEAKER_00", autoName: nil, speakingTime: 60),
        ]
        let names = ["SPEAKER_00": "Alice", "SPEAKER_01": "Bob"]
        let mapping = SpeakerNamingView.buildSpeakerMapping(speakers: speakers, names: names)
        XCTAssertEqual(mapping, ["SPEAKER_00": "Alice"])
    }

    // MARK: - Pure Function: filterByQuery

    func testFilterByQueryEmptyReturnsUnchanged() {
        let names = ["Alpha", "Bravo", "Speaker D"]
        XCTAssertEqual(SpeakerNamingView.filterByQuery(names: names, query: ""), names)
    }

    func testFilterByQueryWhitespaceReturnsUnchanged() {
        let names = ["Alpha", "Bravo"]
        XCTAssertEqual(SpeakerNamingView.filterByQuery(names: names, query: "   "), names)
    }

    func testFilterByQueryPrefixOfFirstToken() {
        // "Tea" matches the prefix of "Teams" and "Teal".
        let names = ["Speaker Z", "Teams", "Bravo", "Teal"]
        XCTAssertEqual(
            SpeakerNamingView.filterByQuery(names: names, query: "Tea"),
            ["Teams", "Teal"],
        )
    }

    func testFilterByQuerySecondTokenPrefix() {
        // "Mü" matches the second token "Münze".
        let names = ["Speaker Z", "Speaker Münze", "Speaker D"]
        XCTAssertEqual(
            SpeakerNamingView.filterByQuery(names: names, query: "Mü"),
            ["Speaker Münze"],
        )
    }

    func testFilterByQueryContainsTier() {
        // "an" — "Antares" prefix tier, "Susan" contains tier.
        let names = ["Susan", "Antares", "Speaker C"]
        XCTAssertEqual(
            SpeakerNamingView.filterByQuery(names: names, query: "an"),
            ["Antares", "Susan"],
        )
    }

    func testFilterByQueryCaseInsensitive() {
        XCTAssertEqual(
            SpeakerNamingView.filterByQuery(names: ["Alpha"], query: "alp"),
            ["Alpha"],
        )
    }

    func testFilterByQueryNoMatch() {
        XCTAssertTrue(
            SpeakerNamingView.filterByQuery(names: ["Alpha", "Bravo"], query: "zz").isEmpty,
        )
    }

    // MARK: - Pure Function: rankedKnownNames

    func testRankedKnownNamesAutoNameMatchFirst() {
        // First-token "Bravo" → both "Bravo …" entries rank ahead.
        let ranked = SpeakerNamingView.rankedKnownNames(
            known: ["Alpha Berger", "Bravo Schmidt", "Speaker D Klein", "Bravo Münze"],
            autoName: "Bravo",
            participants: [],
        )
        XCTAssertEqual(ranked, ["Bravo Schmidt", "Bravo Münze", "Alpha Berger", "Speaker D Klein"])
    }

    func testRankedKnownNamesEmptyAutoNameDoesNotPromote() {
        let ranked = SpeakerNamingView.rankedKnownNames(
            known: ["Alpha Klein", "Bravo Schmidt"],
            autoName: "",
            participants: [],
        )
        XCTAssertEqual(ranked, ["Alpha Klein", "Bravo Schmidt"])
    }

    // MARK: - Pure Function: computeInitialNames

    func testComputeInitialNamesFromAutoMapping() {
        let speakers: [(label: String, autoName: String?, speakingTime: Double)] = [
            (label: "SPEAKER_00", autoName: "Speaker A", speakingTime: 60),
            (label: "SPEAKER_01", autoName: nil, speakingTime: 30),
            (label: "SPEAKER_02", autoName: "Speaker B", speakingTime: 45),
        ]
        let names = SpeakerNamingView.computeInitialNames(speakers: speakers)
        XCTAssertEqual(names, ["SPEAKER_00": "Speaker A", "SPEAKER_01": "", "SPEAKER_02": "Speaker B"])
    }

    // MARK: - Audio Playback

    func testPlayButtonHiddenWhenNoAudioPath() throws {
        // Default makeData() has audioPath = nil
        let sut = SpeakerNamingView(data: makeData()) { _ in }
        let body = try sut.inspect()
        let images = body.findAll(ViewType.Image.self)
        let hasPlayIcon = images.contains { (try? $0.actualImage().name()) == "play.circle.fill" }
        XCTAssertFalse(hasPlayIcon, "Play button should be hidden when audioPath is nil")
    }

    func testPlayButtonShownWhenAudioPathPresent() throws {
        let dataWithAudio = PipelineQueue.SpeakerNamingData(
            jobID: UUID(),
            meetingTitle: "Test",
            mapping: ["SPEAKER_00": "SPEAKER_00"],
            speakingTimes: ["SPEAKER_00": 60],
            embeddings: ["SPEAKER_00": [0.1, 0.2, 0.3]],
            audioPath: URL(fileURLWithPath: "/tmp/audio.wav"),
            segments: [.init(start: 0, end: 5, speaker: "SPEAKER_00")],
            participants: [],
            isDualSource: false,
        )
        let sut = SpeakerNamingView(data: dataWithAudio) { _ in }
        let body = try sut.inspect()
        // Play button uses system image "play.circle.fill"
        let images = body.findAll(ViewType.Image.self)
        let hasPlayIcon = images.contains { (try? $0.actualImage().name()) == "play.circle.fill" }
        XCTAssertTrue(hasPlayIcon, "Play button should be shown when audioPath is present")
    }

    // MARK: - knownChips render branch (requires non-empty knownSpeakerNames)

    func testRendersKnownLabelWhenKnownSpeakerNamesProvided() throws {
        let sut = SpeakerNamingView(
            data: makeData(),
            knownSpeakerNames: ["Alice", "Bob"],
        ) { _ in }
        let body = try sut.inspect()
        XCTAssertNoThrow(try body.find(text: "Known:"))
    }

    func testRendersKnownChipForEachKnownSpeakerName() throws {
        let sut = SpeakerNamingView(
            data: makeData(),
            knownSpeakerNames: ["Alice", "Bob", "Charlie"],
        ) { _ in }
        let body = try sut.inspect()
        XCTAssertNoThrow(try body.find(button: "Alice"))
        XCTAssertNoThrow(try body.find(button: "Bob"))
        XCTAssertNoThrow(try body.find(button: "Charlie"))
    }

    // MARK: - More button (collapsed → expanded chip list)

    func testMoreChipAppearsWhenKnownNamesExceedCollapsedLimit() throws {
        // Limit is 8; provide 10 to force a "More (2)…" chip to render.
        let manyNames = (0 ..< 10).map { "Speaker\($0)" }
        let sut = SpeakerNamingView(
            data: makeData(),
            knownSpeakerNames: manyNames,
        ) { _ in }
        let body = try sut.inspect()
        XCTAssertNoThrow(try body.find(button: "More (2)…"))
    }

    func testMoreChipHiddenWhenKnownNamesAtOrBelowCollapsedLimit() throws {
        let eightNames = (0 ..< 8).map { "Speaker\($0)" }
        let sut = SpeakerNamingView(
            data: makeData(),
            knownSpeakerNames: eightNames,
        ) { _ in }
        let body = try sut.inspect()
        // Any chip whose label starts with "More" would indicate the
        // collapse/expand control is showing — there shouldn't be one.
        let buttons = body.findAll(ViewType.Button.self)
        let hasMore = buttons.contains { btn in
            (try? btn.labelView().text().string().hasPrefix("More")) == true
        }
        XCTAssertFalse(hasMore)
    }

    // MARK: - Participant chips

    func testRendersParticipantChipsWhenParticipantsProvided() throws {
        let data = PipelineQueue.SpeakerNamingData(
            jobID: UUID(),
            meetingTitle: "Standup",
            mapping: ["SPEAKER_00": "SPEAKER_00"],
            speakingTimes: ["SPEAKER_00": 60],
            embeddings: ["SPEAKER_00": [0.1, 0.2, 0.3]],
            audioPath: nil,
            segments: [],
            participants: ["Dave", "Eve"],
            isDualSource: false,
        )
        let sut = SpeakerNamingView(data: data) { _ in }
        let body = try sut.inspect()
        XCTAssertNoThrow(try body.find(button: "Dave"))
        XCTAssertNoThrow(try body.find(button: "Eve"))
    }

    // MARK: - Known speakers also in participants are de-duplicated

    func testKnownNameAlreadyInParticipantsIsNotShownTwice() throws {
        // "Dave" is both a participant AND a known speaker. The Known: row
        // must skip him — chipping the same name twice would let the user
        // tap the "wrong" one and surfaces no extra information.
        let data = PipelineQueue.SpeakerNamingData(
            jobID: UUID(),
            meetingTitle: "Standup",
            mapping: ["SPEAKER_00": "SPEAKER_00"],
            speakingTimes: ["SPEAKER_00": 60],
            embeddings: ["SPEAKER_00": [0.1, 0.2, 0.3]],
            audioPath: nil,
            segments: [],
            participants: ["Dave"],
            isDualSource: false,
        )
        let sut = SpeakerNamingView(
            data: data,
            knownSpeakerNames: ["Dave", "Eve"],
        ) { _ in }
        let body = try sut.inspect()
        // "Eve" should still show up under Known:
        XCTAssertNoThrow(try body.find(button: "Eve"))
        // "Dave" only shows once (participant chip), not in Known: row.
        let daveButtons = body.findAll(ViewType.Button.self).filter { btn in
            (try? btn.labelView().text().string()) == "Dave"
        }
        XCTAssertEqual(daveButtons.count, 1)
    }

    // MARK: - Name field identifier

    /// The name field carries `A11yID.speakerName(label)`. That string is the
    /// handle the out-of-process driver behind `scripts/e2e-app.sh
    /// --naming-switch` finds a row by, and nothing else in the unit suite reads
    /// it: `SpeakerNamingFieldIdentityTests` locates rows by the seed they show,
    /// because a SwiftUI identifier never reaches the backing `NSTextField`.
    /// Findable here only because the field is a plain `TextField`; ViewInspector
    /// cannot see into the `NSViewRepresentable` it replaced (issue #702).
    /// What a tap or a `setInput` on this field then does to the row is
    /// asserted in `SpeakerNamingRowWritesTests`, which is where the write
    /// side of the naming rows lives.
    func testNameFieldCarriesTheSpeakerIdentifier() throws {
        let sut = SpeakerNamingView(data: makeData()) { _ in }
        // Direct finder, not the predicate form: on failure it names the
        // identifier it looked for, where the predicate form reports only that
        // the search threw.
        let field = try sut.inspect().find(viewWithAccessibilityIdentifier: A11yID.speakerName("SPEAKER_00"))
        XCTAssertNoThrow(try field.textField(), "the control carrying A11yID.speakerName(label) must be the text field")
    }

    /// Every row has such a field, so "Name" would not say whose.
    func testTheLabelOfANameFieldSaysWhichSpeaker() throws {
        let speakers = ["SPEAKER_00", "SPEAKER_01"]
        let data = makeData(
            mapping: Dictionary(uniqueKeysWithValues: speakers.map { ($0, $0) }), speakingTimes: ["SPEAKER_00": 60, "SPEAKER_01": 30],
        )
        let sut = SpeakerNamingView(data: data) { _ in }
        for speaker in speakers {
            let field = try sut.inspect().find(viewWithAccessibilityIdentifier: A11yID.speakerName(speaker))
            XCTAssertEqual(try field.accessibilityLabel().string(), "Name of \(speaker)")
        }
    }

    // MARK: - longestSegment (pure)

    /// `playSpeakerSnippet` plays the longest segment per speaker so the
    /// preview is the speaker's most representative utterance. Extracted as
    /// a static helper; the detached audio-load path is integration-only.
    private func segment(speaker: String, start: Double, end: Double)
        -> PipelineQueue.SpeakerNamingData.Segment {
        PipelineQueue.SpeakerNamingData.Segment(start: start, end: end, speaker: speaker)
    }

    func testLongestSegmentPicksLongestForLabel() throws {
        let segs = [
            segment(speaker: "A", start: 0, end: 1),
            segment(speaker: "A", start: 5, end: 10), // 5s — longest A
            segment(speaker: "A", start: 12, end: 13),
            segment(speaker: "B", start: 0, end: 100), // huge B, must be ignored
        ]
        let picked = try XCTUnwrap(SpeakerNamingView.longestSegment(forSpeaker: "A", in: segs))
        XCTAssertEqual(picked.start, 5)
        XCTAssertEqual(picked.end, 10)
    }

    func testLongestSegmentReturnsNilForUnknownSpeaker() {
        let segs = [segment(speaker: "A", start: 0, end: 1)]
        XCTAssertNil(SpeakerNamingView.longestSegment(forSpeaker: "C", in: segs))
    }

    func testLongestSegmentReturnsNilForEmptyInput() {
        XCTAssertNil(SpeakerNamingView.longestSegment(forSpeaker: "A", in: []))
    }

    // MARK: - Keyboard grace period

    /// Regression test for the ~19% auto-confirm bug surfaced in
    /// `pipeline_log.jsonl` analysis on 2026-05-20: stray Enter from the
    /// previous-focused app fires Confirm within 2-3 s of the dialog
    /// appearing. With a positive `gracePeriod`, the Confirm button must
    /// start disabled so the stray keystroke is dropped.
    func testConfirmDisabledDuringGracePeriod() throws {
        let sut = SpeakerNamingView(data: makeData(), gracePeriod: 1.0) { _ in }
        let body = try sut.inspect()
        let confirm = try body.find(button: "Confirm")
        XCTAssertTrue(
            confirm.isDisabled(),
            "Confirm must be disabled during the keyboard-grace period",
        )
    }

    func testSkipDisabledDuringGracePeriod() throws {
        let sut = SpeakerNamingView(data: makeData(), gracePeriod: 1.0) { _ in }
        let body = try sut.inspect()
        let skip = try body.find(button: "Skip")
        XCTAssertTrue(
            skip.isDisabled(),
            "Skip must be disabled during the keyboard-grace period",
        )
    }

    /// Re-run is a deliberate click-only action (no `.keyboardShortcut`) so
    /// the grace period doesn't need to gate it. Pinning this here also
    /// guards against a future refactor that adds a keyboard shortcut to
    /// Re-run without restoring the grace gate.
    func testRerunNotDisabledDuringGracePeriod() throws {
        let sut = SpeakerNamingView(data: makeData(), gracePeriod: 1.0) { _ in }
        let body = try sut.inspect()
        let rerun = try body.find(button: "Re-run")
        XCTAssertFalse(
            rerun.isDisabled(),
            "Re-run must remain clickable during the keyboard-grace period",
        )
    }

    /// When `gracePeriod = 0` (test-only shortcut, also a safety hatch),
    /// buttons must be active immediately so existing tap-based tests work.
    func testConfirmAndSkipEnabledWhenGracePeriodIsZero() throws {
        let sut = SpeakerNamingView(data: makeData(), gracePeriod: 0) { _ in }
        let body = try sut.inspect()
        let confirm = try body.find(button: "Confirm")
        let skip = try body.find(button: "Skip")
        XCTAssertFalse(confirm.isDisabled())
        XCTAssertFalse(skip.isDisabled())
    }

    // MARK: - Re-run speaker range

    func testInitialRerunRangeIsOneMoreThanShownAsAnExactCount() {
        XCTAssertEqual(SpeakerNamingView.initialRerunRange(speakerCount: 3), .exactly(4))
        XCTAssertEqual(SpeakerNamingView.initialRerunRange(speakerCount: 0), .exactly(2))
        XCTAssertEqual(SpeakerNamingView.initialRerunRange(speakerCount: 1), .exactly(2))
    }

    /// Seeded within Offline's cap, so the menus never start outside their
    /// choices.
    func testInitialRerunRangeStaysWithinTheOfflineCap() {
        XCTAssertEqual(SpeakerNamingView.initialRerunRange(speakerCount: 25), .exactly(20))
    }

    /// Picks `value` in the re-run menu `identifier`, then presses Re-run and
    /// returns the range it carried. The range lives in `SpeakerNamingRowState`,
    /// an object, so the second inspection sees the first one's write.
    private func rerunRange(
        after picks: [(identifier: String, value: Int?)],
    ) throws -> SpeakerCountRange? {
        var captured: PipelineQueue.SpeakerNamingResult?
        let sut = SpeakerNamingView(data: makeData(), currentDiarizerMode: .offline, gracePeriod: 0) { captured = $0 }
        for pick in picks {
            try sut.inspect().find(viewWithAccessibilityIdentifier: pick.identifier)
                .find(ViewType.Picker.self).select(value: pick.value)
        }
        try sut.inspect().find(button: "Re-run").tap()
        guard case let .rerunWithMode(_, range) = captured else {
            XCTFail("Expected .rerunWithMode, got " + String(describing: captured))
            return nil
        }
        return range
    }

    /// Wiring: each re-run menu's pick reaches the range the Re-run carries.
    func testRerunCarriesTheMinimumPick() throws {
        let seed = SpeakerNamingView.initialRerunRange(speakerCount: 1)
        XCTAssertEqual(
            try rerunRange(after: [(A11yID.rerunMinPicker, 1)]),
            SpeakerCountRange(min: 1, max: seed.max),
        )
    }

    func testRerunCarriesTheMaximumPick() throws {
        let seed = SpeakerNamingView.initialRerunRange(speakerCount: 1)
        XCTAssertEqual(
            try rerunRange(after: [(A11yID.rerunMaxPicker, 7)]),
            SpeakerCountRange(min: seed.min, max: 7),
        )
    }

    /// The case the old steppers broke, in the dialog: 10 then 14 is 10...14.
    func testRerunCarriesAMinimumThenMaximumPick() throws {
        XCTAssertEqual(
            try rerunRange(after: [(A11yID.rerunMinPicker, 10), (A11yID.rerunMaxPicker, 14)]),
            SpeakerCountRange(min: 10, max: 14),
        )
    }

    /// The range is Offline-only: in Sortformer or Nemotron 3 mode the re-run
    /// menus are disabled, because a pick there would do nothing. Disabled
    /// rather than hidden, so the row keeps its width in every mode
    /// (`SpeakerNamingWindowWidthTests`). Offline, and the enrollment caller,
    /// which has no mode, enables them.
    func testRerunMenusAreEnabledOnlyForOffline() throws {
        for mode in [DiarizerMode.sortformer, .nemotron, .offline, nil] {
            let body = try SpeakerNamingView(data: makeData(), currentDiarizerMode: mode, gracePeriod: 0) { _ in }
                .inspect()
            let expectDisabled = mode == .sortformer || mode == .nemotron
            for identifier in [A11yID.rerunMinPicker, A11yID.rerunMaxPicker] {
                let picker = try body.find(viewWithAccessibilityIdentifier: identifier).find(ViewType.Picker.self)
                XCTAssertEqual(picker.isDisabled(), expectDisabled, "\(String(describing: mode)) \(identifier)")
            }
        }
    }

    /// A caller with no mode picker (the enrollment flow) still says which mode
    /// its re-run runs in, and the range menus follow it; the answer keeps the
    /// legacy `.rerun` shape.
    func testAFixedRerunModeDisablesTheMenusWithoutAModePicker() throws {
        var captured: PipelineQueue.SpeakerNamingResult?
        let sut = SpeakerNamingView(data: makeData(), fixedRerunMode: .sortformer, gracePeriod: 0) { captured = $0 }
        let body = try sut.inspect()
        XCTAssertThrowsError(try body.find(viewWithAccessibilityIdentifier: A11yID.rerunModePicker))
        XCTAssertTrue(
            try body.find(viewWithAccessibilityIdentifier: A11yID.rerunMinPicker)
                .find(ViewType.Picker.self).isDisabled(),
        )
        try body.find(button: "Re-run").tap()
        guard case .rerun = captured else {
            XCTFail("Expected .rerun, got " + String(describing: captured))
            return
        }
    }

    /// A mode flip leaves the picked range alone: the other modes ignore it,
    /// so nothing clamps it, and flipping back to Offline finds it unchanged.
    func testAModeFlipDoesNotRewriteTheRerunRange() throws {
        let picker = try SpeakerNamingView(data: makeData(), currentDiarizerMode: .offline, gracePeriod: 0) { _ in }
            .inspect().find(viewWithAccessibilityIdentifier: A11yID.rerunModePicker)
        XCTAssertThrowsError(
            try picker.callOnChange(oldValue: DiarizerMode.offline, newValue: DiarizerMode.sortformer),
            "the mode picker must not carry a handler that rewrites the range",
        )
    }

    func testRerunFiresRerunWithModeWhenCurrentModeIsSet() throws {
        // Whenever the caller supplies a `currentDiarizerMode`, the Re-run
        // button always fires `.rerunWithMode(picked, count)` — even when
        // the picker matches the recorded mode. This makes the picker
        // authoritative; lateDiarization sees an explicit mode and uses
        // the mode-aware factory rather than falling back to the global
        // setting (which can differ if the user touched Settings between
        // recording and re-run).
        var captured: PipelineQueue.SpeakerNamingResult?
        let sut = SpeakerNamingView(
            data: makeData(),
            currentDiarizerMode: .offline,
            gracePeriod: 0,
        ) { result in captured = result }
        try sut.inspect().find(button: "Re-run").tap()
        guard case let .rerunWithMode(mode, _) = captured else {
            XCTFail("Expected .rerunWithMode when currentDiarizerMode is set, got \(String(describing: captured))")
            return
        }
        XCTAssertEqual(mode, .offline)
    }

    func testModePickerHiddenWhenCurrentModeIsNil() throws {
        // Voice-enrollment caller doesn't pass currentDiarizerMode. The
        // picker must be hidden in that flow — otherwise the user can
        // pick Sortformer but the Re-run button always emits `.rerun`
        // (legacy shape), silently discarding the mode choice.
        let sut = SpeakerNamingView(data: makeData(), gracePeriod: 0) { _ in }
        let body = try sut.inspect()
        XCTAssertThrowsError(
            try body.find(viewWithAccessibilityIdentifier: A11yID.rerunModePicker),
            "Mode picker must not render when currentDiarizerMode is nil",
        )
    }

    func testModePickerShownWhenCurrentModeIsSet() throws {
        let sut = SpeakerNamingView(
            data: makeData(),
            currentDiarizerMode: .offline,
            gracePeriod: 0,
        ) { _ in }
        let body = try sut.inspect()
        XCTAssertNoThrow(
            try body.find(viewWithAccessibilityIdentifier: A11yID.rerunModePicker),
        )
    }

    /// Pins the *contract* for the Sortformer path: with the mode picker
    /// shown, Re-run carries `.rerunWithMode` with the current mode. The
    /// range across a mode flip is `testAModeFlipDoesNotRewriteTheRerunRange`.
    func testRerunWithSortformerModeCarriesMode() throws {
        var captured: PipelineQueue.SpeakerNamingResult?
        let sut = SpeakerNamingView(
            data: makeData(),
            currentDiarizerMode: .sortformer,
            gracePeriod: 0,
        ) { result in captured = result }
        try sut.inspect().find(button: "Re-run").tap()
        guard case let .rerunWithMode(mode, _) = captured else {
            XCTFail("Expected .rerunWithMode, got \(String(describing: captured))")
            return
        }
        XCTAssertEqual(mode, .sortformer)
    }

    /// Wiring: the dialog hands the job's source kind to the hint.
    func testDualSourceCapHintStatesTheCapPerTrack() throws {
        let sut = SpeakerNamingView(
            data: makeData(isDualSource: true),
            currentDiarizerMode: .sortformer,
            gracePeriod: 0,
        ) { _ in }
        XCTAssertEqual(
            try sut.inspect().find(viewWithAccessibilityIdentifier: A11yID.speakerCapHint).text().string(),
            "Sortformer caps at 4 speakers in the call audio and 4 on your microphone. "
                + "Offline has no such limit when it detects the count; switch to it for larger meetings.",
        )
    }

    /// The re-run picker lists its modes by hand, so a new mode has to be
    /// added there as well: a job diarized in Nemotron 3 mode opens the
    /// dialog with that mode selected, and without its segment the picker
    /// would hold a selection it cannot show. The picker's own write lands in
    /// `@State` and cannot be read back here (see gui-testing.md), so
    /// this pins the segment, the cap hint and the mode the Re-run carries.
    func testRerunWithNemotronModeCarriesModeAndShowsCap() throws {
        var captured: PipelineQueue.SpeakerNamingResult?
        let sut = SpeakerNamingView(
            data: makeData(),
            currentDiarizerMode: .nemotron,
            gracePeriod: 0,
        ) { result in captured = result }
        let body = try sut.inspect()
        let picker = try body.find(viewWithAccessibilityIdentifier: A11yID.rerunModePicker)
        XCTAssertNoThrow(try picker.find(text: DiarizerMode.nemotron.shortLabel))
        XCTAssertEqual(
            try body.find(viewWithAccessibilityIdentifier: A11yID.speakerCapHint).text().string(),
            "Nemotron 3 caps at 8 speakers. "
                + "Offline has no such limit when it detects the count; switch to it for larger meetings.",
        )
        try body.find(button: "Re-run").tap()
        guard case let .rerunWithMode(mode, range) = captured else {
            XCTFail("Expected .rerunWithMode, got \(String(describing: captured))")
            return
        }
        XCTAssertEqual(mode, .nemotron)
        XCTAssertEqual(range, SpeakerNamingView.initialRerunRange(speakerCount: 1))
    }
}
