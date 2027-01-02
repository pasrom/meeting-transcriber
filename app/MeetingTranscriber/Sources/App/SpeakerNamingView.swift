// swiftlint:disable file_length
import Core
import Pipeline
import SwiftUI

/// Format seconds as "Xs" or "M:SS".
func formattedTime(_ seconds: Double) -> String {
    let m = Int(seconds) / 60
    let s = Int(seconds) % 60
    return m > 0 ? "\(m):\(String(format: "%02d", s))" : "\(s)s"
}

/// Window that lets the user name speakers after diarization.
struct SpeakerNamingView: View { // swiftlint:disable:this type_body_length
    let data: PipelineQueue.SpeakerNamingData
    /// Names of speakers known from previous meetings, surfaced as quick-pick chips
    /// in addition to the current meeting's participants. Empty array hides the row.
    let knownSpeakerNames: [String]
    /// Diarizer mode used to produce `data`. Initial value for the re-run
    /// mode picker. `nil` for legacy jobs without a recorded mode — the
    /// picker initialises to `.offline` in that case.
    let currentDiarizerMode: DiarizerMode?
    /// Number of jobs currently waiting for speaker naming. Part of the grace
    /// gate's identity, not display state: a job arriving here force-activates
    /// the app, so the buttons must re-lock even though the displayed data is
    /// unchanged. See `NamingGraceKey`.
    let pendingJobCount: Int
    /// Invoked when the user asks to dismiss the dialog (Escape). Closing is a
    /// no-op for the job — it stays `.speakerNamingPending` and can be reopened
    /// from the menu bar — which is what makes it a safe thing to bind a stray
    /// keystroke to. `nil` for hosts with no window to close (voice enrollment
    /// renders this view inline), where Escape stays inert.
    let onDismissRequest: (() -> Void)?
    /// Hands an answer to the host. Returns why the host did not take it, nil
    /// when it did; a refused answer leaves the dialog usable and says why.
    let onAnswer: (PipelineQueue.SpeakerNamingResult) -> String?
    /// Something the host has to say about the job before any answer, shown
    /// where a refused answer's reason goes: why its last re-run came back
    /// with nothing.
    private(set) var notice: String?
    /// What a program outside the app suggests, offered and never filled in.
    private(set) var suggestions: SpeakerNameSuggestions?

    /// Window after the dialog appears (or after Re-run produces a fresh `data.revision`)
    /// during which Confirm and Skip remain disabled. Plain Return has a rule of its own on top
    /// (`NamingReturnKeyGate`). Prevents accidental confirms from
    /// stray Enter/Escape keystrokes that leak from another app's focus when
    /// `bringWindowToFront` steals focus mid-keystroke. Historical pipeline_log data
    /// shows ~19% of speaker-naming sessions exiting within 2-3 s — an isolated cluster
    /// outside the log-normal human-confirm distribution.
    static let defaultKeyboardGracePeriod: TimeInterval = 0.75

    let gracePeriod: TimeInterval

    /// See `fittingLimitedHeight()`.
    private var fitsLimitedHeight = false

    /// Reads the WAV a play button plays from the files and spans to try, best
    /// first. Replaced only by the tests that check which file and span a
    /// button asks for; it runs off the main thread.
    var sampleLoader: @Sendable ([PipelineQueue.SpeakerNamingData.SampleSource]) -> Data? = { sources in
        Self.sampleWAVData(from: sources)
    }

    /// Tells VoiceOver. Replaced only by tests.
    var announce: (String) -> Void = { AccessibilityNotification.Announcement($0).post() }

    /// Whether the user opened the window themselves (voice enrollment), so it
    /// took the focus from nobody. Plain Return then needs a name, not a click.
    private(set) var openedByUser = false

    static let returnHint = "Press Command-Return to confirm."
    /// Command-Return would confirm with no name too, which enrolls nobody.
    static let nameHint = "Enter a name to confirm."

    init(
        data: PipelineQueue.SpeakerNamingData,
        knownSpeakerNames: [String] = [],
        currentDiarizerMode: DiarizerMode? = nil,
        fixedRerunMode: DiarizerMode? = nil,
        pendingJobCount: Int = 1,
        gracePeriod: TimeInterval = Self.defaultKeyboardGracePeriod,
        openedByUser: Bool = false,
        onDismissRequest: (() -> Void)? = nil,
        onComplete: @escaping (PipelineQueue.SpeakerNamingResult) -> Void,
    ) {
        // Labelled on purpose: a trailing closure would be ambiguous between
        // the two inits, which both end in a closure.
        self.init(
            data: data, knownSpeakerNames: knownSpeakerNames,
            currentDiarizerMode: currentDiarizerMode, fixedRerunMode: fixedRerunMode,
            pendingJobCount: pendingJobCount,
            gracePeriod: gracePeriod, onDismissRequest: onDismissRequest,
            // swiftlint:disable:next trailing_closure
            onAnswer: { result in
                onComplete(result)
                return nil
            },
        )
        self.openedByUser = openedByUser
    }

    /// For a host that can refuse an answer: `onAnswer` returns the reason, and
    /// the dialog shows it instead of going dead on an answer nobody took. A
    /// factory rather than a second public init, which would make every
    /// trailing-closure call of the other one ambiguous.
    /// `suggestions` has no default, so that a host cannot forget them.
    static func answering(
        data: PipelineQueue.SpeakerNamingData,
        suggestions: SpeakerNameSuggestions?,
        knownSpeakerNames: [String] = [],
        currentDiarizerMode: DiarizerMode? = nil,
        pendingJobCount: Int = 1,
        gracePeriod: TimeInterval = Self.defaultKeyboardGracePeriod,
        onDismissRequest: (() -> Void)? = nil,
        notice: String? = nil,
        onAnswer: @escaping (PipelineQueue.SpeakerNamingResult) -> String?,
    ) -> Self {
        var view = Self(
            data: data, knownSpeakerNames: knownSpeakerNames,
            currentDiarizerMode: currentDiarizerMode, fixedRerunMode: nil, pendingJobCount: pendingJobCount,
            gracePeriod: gracePeriod, onDismissRequest: onDismissRequest, onAnswer: onAnswer,
        )
        view.notice = notice
        view.suggestions = suggestions
        return view
    }

    /// `fixedRerunMode` is for a caller that offers no mode choice
    /// (`currentDiarizerMode` nil, so no mode picker) but whose re-run runs in
    /// a known mode: the enrollment flow, which diarizes in the Settings mode.
    /// It decides whether the range menus apply.
    private init(
        data: PipelineQueue.SpeakerNamingData,
        knownSpeakerNames: [String],
        currentDiarizerMode: DiarizerMode?,
        fixedRerunMode: DiarizerMode?,
        pendingJobCount: Int,
        gracePeriod: TimeInterval,
        onDismissRequest: (() -> Void)?,
        onAnswer: @escaping (PipelineQueue.SpeakerNamingResult) -> String?,
    ) {
        self.data = data
        self.knownSpeakerNames = knownSpeakerNames
        self.currentDiarizerMode = currentDiarizerMode
        self.pendingJobCount = pendingJobCount
        self.gracePeriod = gracePeriod
        self.onDismissRequest = onDismissRequest
        self.onAnswer = onAnswer
        // Seed `names` and the re-run range synchronously so the view renders
        // its fields and chip rows with the right contents on first body
        // evaluation. `.onAppear` re-runs the same logic for belt-and-braces,
        // but this lets ViewInspector tests + tests that never trigger the
        // SwiftUI lifecycle still see the correct surface.
        let speakerList = Self.computeSpeakers(from: data)
        let initialMode = currentDiarizerMode ?? fixedRerunMode ?? .offline
        _rows = State(
            initialValue: SpeakerNamingRowState(
                names: Self.computeInitialNames(speakers: speakerList),
                rerunRange: Self.initialRerunRange(speakerCount: speakerList.count),
                revision: data.revision,
            ),
        )
        _rerunMode = State(initialValue: initialMode)
        // Initialize the grace-period gate to "active" when the period is positive
        // so the buttons start disabled. When tests pass gracePeriod = 0 the gate
        // starts open (no grace) and the unlock task is a no-op.
        _keyboardGracePeriodActive = State(initialValue: gracePeriod > 0)
    }

    /// The range the re-run menus start at: one speaker more than the
    /// dialog shows (at least two) as an exact count, the usual correction,
    /// within Offline's cap so the menus never start out of range. Only
    /// Offline reads it. Pure so tests can pin it without instantiating the view.
    static func initialRerunRange(speakerCount: Int) -> SpeakerCountRange {
        SpeakerCountRange.exactly(max(2, speakerCount + 1)).clamped(toCap: DiarizerMode.offline.speakerCap)
    }

    /// Cap hint under the re-run controls. A dual-source job diarizes the app
    /// track and the microphone track separately, so the cap holds for each
    /// of them and the hint says so. Offline has no such limit when it detects
    /// the count, so it is the mode to switch to.
    static func capHint(for mode: DiarizerMode, isDualSource: Bool) -> String {
        let cap = mode.speakerCap
        let scope = isDualSource
            ? "\(cap) speakers in the call audio and \(cap) on your microphone"
            : "\(cap) speakers"
        return "\(mode.shortLabel) caps at \(scope). "
            + "Offline has no such limit when it detects the count; switch to it for larger meetings."
    }

    /// Identity of the current grace window. Changing it re-locks the buttons.
    var graceKey: NamingGraceKey {
        NamingGraceKey(revision: data.revision, pendingJobCount: pendingJobCount)
    }

    @State private var keyboardGracePeriodActive: Bool = true
    /// Whether plain Return confirms or only says how to.
    /// Everything the user changes in the dialog: the name per label, which
    /// rows are expanded and the re-run range. A reference type held in `@State`, so a write
    /// is observable from outside the view (see `SpeakerNamingRowState`).
    @State private var rows: SpeakerNamingRowState
    /// Which job this view has already answered for, and why the host refused
    /// the last answer. See `NamingAnswerGate`.
    @State private var answerGate = NamingAnswerGate()
    @State private var samples = SpeakerSamplePlayer()
    @State private var rerunMode: DiarizerMode = .offline
    /// Number of chips a collapsible row shows by default before "More…" appears.
    private static let chipsCollapsedLimit = 8

    /// Width bounds of the dialog. The scene sizes the window to its content
    /// (`.windowResizability(.contentSize)`), so the window is exactly as wide
    /// as the content's ideal width allows. A chip row asked for its ideal
    /// size gets no width to wrap at and answers with all chips on one line,
    /// so without a maximum here a meeting with many participants, or an
    /// expanded "More" list, opened the window several screens wide. Bounded,
    /// the rows are offered a width and wrap. No fixed ideal width: the content
    /// still sets it within these bounds, so the re-run row (a fixed 280 pt mode
    /// picker, the two speaker menus and the button) keeps the width it needs. The
    /// minimum is a floor only (`WidthFloor`): the re-run row, fixed at its
    /// ideal width, raises the window's minimum above it (issue #1056).
    static let minWidth: CGFloat = 400
    static let maxWidth: CGFloat = 900

    /// About one speaker row: what is left of the list in a small sheet.
    private static let minListHeight: CGFloat = 90

    private var listHeight: CGFloat {
        min(CGFloat(speakers.count) * 120, 500)
    }

    /// For a host that may give the dialog less height than it asks for: the
    /// speaker list then shrinks and scrolls. macOS keeps a sheet within the
    /// window it hangs from, and with the list at its full height the title and
    /// the buttons were cut off. The naming window has no such limit and keeps
    /// the full height, so it grows with a meeting of more speakers.
    func fittingLimitedHeight() -> Self {
        var view = self
        view.fitsLimitedHeight = true
        return view
    }

    private var speakers: [(label: String, autoName: String?, speakingTime: Double)] {
        Self.computeSpeakers(from: data)
    }

    /// Re-run controls: mode picker, minimum and maximum speaker menus
    /// ("Any" = no bound, enabled in Offline only), and the Re-run button. Re-run posts
    /// `.rerunWithMode(mode, range)` when the caller tracks the job's mode,
    /// otherwise the legacy `.rerun(range)` form.
    private var rerunSection: some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                Text("Wrong count?").font(.caption).foregroundStyle(.secondary)
                // Hide the mode picker for callers that don't track per-job
                // diarizer mode (currently the voice-enrollment flow): they
                // can't honour `.rerunWithMode`, so a visible-but-inert
                // picker would silently discard the user's choice.
                if currentDiarizerMode != nil {
                    rerunModePicker
                }
                rerunRangeMenus
                rerunButton
            }
            // The row never gives up width: squeezed, it truncated every label
            // in it to a letter (issue #1056). Fixed at its ideal width, it
            // sets the content's minimum width, and with it the window's.
            .fixedSize(horizontal: true, vertical: false)
            if currentDiarizerMode != nil, rerunMode != .offline {
                Text(Self.capHint(for: rerunMode, isDualSource: data.isDualSource))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier(A11yID.speakerCapHint)
            }
        }
    }

    /// Offline only: Sortformer and Nemotron 3 ignore the range, so the menus
    /// are disabled for them and a flip leaves the picked range as it was for
    /// when Offline is picked again. Disabled rather than hidden (Settings
    /// hides them), so the row, which sets the window's minimum width, keeps
    /// the same width in every mode.
    @ViewBuilder private var rerunRangeMenus: some View {
        let cap = DiarizerMode.offline.speakerCap
        let ignored = rerunMode != .offline
        SpeakerBoundPicker(title: "min", selection: $rows.rerunRange.minBound, cap: cap)
            .font(.caption)
            .fixedSize()
            .disabled(ignored)
            .accessibilityIdentifier(A11yID.rerunMinPicker)
        SpeakerBoundPicker(title: "max", selection: $rows.rerunRange.maxBound, cap: cap)
            .font(.caption)
            .fixedSize()
            .disabled(ignored)
            .accessibilityIdentifier(A11yID.rerunMaxPicker)
    }

    private var rerunModePicker: some View {
        Picker("", selection: $rerunMode) {
            Text(DiarizerMode.sortformer.shortLabel).tag(DiarizerMode.sortformer)
            Text(DiarizerMode.offline.shortLabel).tag(DiarizerMode.offline)
            Text(DiarizerMode.nemotron.shortLabel).tag(DiarizerMode.nemotron)
        }
        .pickerStyle(.segmented)
        .frame(width: 280)
        .font(.caption)
        .accessibilityIdentifier(A11yID.rerunModePicker)
    }

    private var rerunButton: some View {
        Button("Re-run") {
            samples.stop()
            // `nil` currentDiarizerMode = legacy / enrollment caller that
            // doesn't track per-job mode → keep the legacy `.rerun(range)`
            // shape so those consumers stay unaffected. When the caller
            // provides a mode, always fire `.rerunWithMode` so the picker's
            // selection is authoritative — even when it matches the
            // recorded mode. Otherwise lateDiarization would fall back to
            // the no-arg factory (current global setting), which can differ
            // from the recorded mode if the user touched Settings between
            // recording and re-run.
            let range = rows.rerunRange
            answer(currentDiarizerMode != nil ? .rerunWithMode(rerunMode, range) : .rerun(range))
        }
        .font(.caption)
        .accessibilityIdentifier(A11yID.rerunButton)
    }

    static func computeSpeakers(
        from data: PipelineQueue.SpeakerNamingData,
    ) -> [(label: String, autoName: String?, speakingTime: Double)] {
        data.mapping.keys.sorted().map { label in
            let autoName = data.mapping[label]
            let isAutoNamed = autoName != nil && autoName != label
            return (
                label: label,
                autoName: isAutoNamed ? autoName : nil,
                speakingTime: data.speakingTimes[label] ?? 0,
            )
        }
    }

    var body: some View {
        // swiftlint:disable:next closure_body_length
        VStack(spacing: 16) {
            Text("Name Speakers — \"\(data.meetingTitle)\"")
                .font(.headline)
                .padding(.top, 8)

            if let suggestions {
                SuggestedNamesBar(
                    suggestions: suggestions,
                    canFill: !rows.fillable(suggestions, known: knownSpeakerNames).isEmpty,
                ) { rows.useAll(suggestions, known: knownSpeakerNames) }
            }

            ScrollView {
                VStack(spacing: 16) {
                    ForEach(speakers, id: \.label) { speaker in
                        speakerRow(speaker: speaker)
                    }
                }
            }
            .frame(
                minHeight: fitsLimitedHeight ? Self.minListHeight : listHeight,
                idealHeight: listHeight, maxHeight: listHeight,
            )

            Divider()

            rerunSection

            if let refusalMessage = answerGate.refusalMessage ?? notice {
                Text(refusalMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .accessibilityIdentifier(A11yID.namingRefusalMessage)
            }
            if rows.returnKeyGate.showsHint, !(openedByUser && hasName) {
                Text(returnHint)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier(A11yID.namingReturnHint)
            }

            HStack(spacing: 12) {
                // Deliberately no `.keyboardShortcut(.escape)`. Skip accepts the
                // matcher's guesses and then deletes the naming data, so it is
                // irreversible — while Escape means "dismiss this" to everyone
                // who has ever used a Mac. Binding the two made a dismissal
                // silently commit a low-confidence auto-match (issue #577).
                // Escape now closes the window instead (see `onDismissRequest`),
                // which leaves the job pending and re-openable.
                Button("Skip") {
                    answer(.skipped)
                }
                .disabled(keyboardGracePeriodActive)
                .accessibilityIdentifier(A11yID.skipButton)

                Button("Confirm") {
                    confirm()
                }
                // Command-Return. Plain Return is `returnPressed`.
                .keyboardShortcut(.return, modifiers: .command)
                .buttonStyle(.borderedProminent)
                .disabled(keyboardGracePeriodActive)
                .accessibilityIdentifier(A11yID.confirmButton)
            }
            .padding(.bottom, 8)

            escapeDismissShortcut
        }
        .padding()
        .background(NamingInputMonitor { input in
            switch input {
            case .returnKey: returnPressed()

            case .otherKey: rows.returnKeyGate.typed()

            // One during the lock can be aimed at the window that was there before.
            case .click: if !keyboardGracePeriodActive { rows.returnKeyGate.clicked() }

            case .focusLost: rows.returnKeyGate.focusLost()
            }
        })
        .frame(maxWidth: Self.maxWidth, maxHeight: 700)
        .modifier(WidthFloor(width: Self.minWidth))
        .id(data.meetingTitle)
        .onAppear { resetForCurrentPresentation() }
        .onDisappear { samples.stop() }
        // After Re-run, lateDiarization replaces the SpeakerNamingData for
        // the same jobID. Watching `data.revision` (a fresh UUID per
        // instance) fires reliably even when the new mapping happens to be
        // byte-identical to the previous one — otherwise the per-job
        // answer gate kept Confirm/Skip/Re-run dead.
        .onChange(of: data.revision) { _, _ in
            resetForCurrentPresentation()
        }
        // Escape dismisses the window rather than resolving the job. The
        // optional is passed straight through, so a host that supplies none
        // installs no handler at all and Escape keeps bubbling — the voice
        // enrollment flow renders this view in a sheet, where swallowing Escape
        // would silently break sheet-dismisses-on-Escape for one stage only.
        //
        // `onExitCommand` alone is not enough, which is easy to miss: it only
        // sees Escape once something translated the keystroke into
        // `cancelOperation:`, and that translation happens in
        // `interpretKeyEvents:`, which only text-input responders call. With no
        // name field focused, AppKit's fallback emits `cancel:` instead and the
        // handler never runs. The destructive binding this replaced did not have
        // that gap — a `keyboardShortcut` rides the key-equivalent pass, which
        // fires regardless of focus, which is exactly how a stray Escape reached
        // Skip in the first place. So the dismiss is bound both ways (see
        // `escapeDismissShortcut`) rather than trading one blind spot for another.
        .onExitCommand(perform: onDismissRequest)
        // Keyboard-grace gate: keep Confirm + Skip disabled for `gracePeriod`
        // seconds after the dialog appears, after each Re-run produces a fresh
        // `data.revision`, and whenever another job reaches naming and steals
        // focus. The `task(id:)` cancels + restarts when `graceKey` changes,
        // re-locking the buttons each time.
        .task(id: graceKey) {
            guard gracePeriod > 0 else {
                keyboardGracePeriodActive = false
                return
            }
            keyboardGracePeriodActive = true
            try? await Task.sleep(for: .seconds(gracePeriod))
            if !Task.isCancelled {
                keyboardGracePeriodActive = false
            }
        }
        // No onDisappear → .skipped: in the non-blocking architecture closing
        // the window (Cmd+Q, click X, app quit) leaves the job in
        // .speakerNamingPending so the user can re-open later. Explicit Skip
        // button still answers `.skipped`.
    }

    /// Zero-sized carrier for the Escape key equivalent, present only when the
    /// host gave us something to dismiss.
    ///
    /// A button rather than another view modifier because `.cancelAction` is the
    /// documented way onto the key-equivalent pass, and that pass is what makes
    /// Escape work with nothing focused. Not user-visible: the dialog's
    /// affordances stay Skip and Confirm, and closing is already reachable by the
    /// window's close button. Deliberately *not* behind the keyboard-grace gate —
    /// dismissing changes nothing about the job, so there is no accident to
    /// protect against, which is the whole reason Escape was moved here.
    @ViewBuilder private var escapeDismissShortcut: some View {
        if let onDismissRequest {
            Button("", action: onDismissRequest)
                .keyboardShortcut(.cancelAction)
                .opacity(0)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        }
    }

    /// Re-seed all per-presentation state from the current `data`. Called on
    /// first appearance and again whenever `data.revision` changes. The key is
    /// `revision` and not `mapping` on purpose: a re-diarization can produce a
    /// byte-equal `mapping`, and comparing that would swallow the reset.
    private func resetForCurrentPresentation() {
        samples.stop()
        answerGate.reset()
        rows.returnKeyGate = NamingReturnKeyGate()
        // Re-seed `rerunMode` from the prop so cross-job dialog switches
        // (same view identity, different data) start with the correct
        // picker selection instead of inheriting the previous job's mode.
        let mode = currentDiarizerMode ?? rerunMode
        rerunMode = mode
        rows.reset(
            names: Self.computeInitialNames(speakers: speakers),
            rerunRange: Self.initialRerunRange(speakerCount: speakers.count),
            revision: data.revision,
        )
    }

    private func speakerRow(
        speaker: (label: String, autoName: String?, speakingTime: Double),
    ) -> some View {
        // swiftlint:disable:next closure_body_length
        GroupBox {
            // swiftlint:disable:next closure_body_length
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(speaker.label)
                        .font(.subheadline)
                        .fontWeight(.medium)

                    if data.audioPath != nil {
                        Button {
                            playSpeakerSnippet(label: speaker.label)
                        } label: {
                            Image(
                                systemName: samples.playingLabel == speaker.label
                                    ? "stop.circle.fill" : "play.circle.fill",
                            )
                            .foregroundStyle(.blue)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier(A11yID.play(speaker.label))
                    }

                    Spacer()
                    Text("(\(formattedTime(speaker.speakingTime)))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if let autoName = speaker.autoName {
                    Text("Auto: \(autoName)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Unknown")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                // Read here, next to the field, and passed down rather than
                // read inside `suggestionChips`. Beyond feeding the chip
                // filter, this read is what registers the row body's
                // observation dependency on `names`, and that dependency is
                // what redraws the field when a chip writes into it. Measured
                // in a hosted window: mutate the object, the field repaints.
                // A refactor that stops reading `names` while rendering the row
                // would leave chip taps invisible on screen while every
                // in-process test stayed green, since those re-evaluate the
                // body themselves.
                let typed = rows.names[speaker.label] ?? ""
                if let transcript = data.transcript {
                    leaveOutToggle(for: speaker.label, in: transcript)
                }
                if let transcript = data.transcript, rows.leftOut.contains(speaker.label) {
                    Text(Self.leaveOutHint(passages: rows.passages(of: speaker.label, in: transcript)))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier(A11yID.leaveOutHint(speaker.label))
                } else {
                    nameField(for: speaker.label)
                    if let suggestions, let name = suggestions.names[speaker.label], name != typed {
                        SuggestedNameRow(
                            label: speaker.label, name: name, source: suggestions.source, saved: rows.saved(name, among: knownSpeakerNames),
                        ) { rows.use(name, for: speaker.label, of: suggestions.revision) }
                    }
                    suggestionChips(for: speaker, query: typed)
                }
            }
            .padding(4)
        }
    }

    /// Above everything that changes with it, so that it stays under the
    /// pointer.
    private func leaveOutToggle(
        for label: String, in transcript: PipelineQueue.SpeakerNamingData.TranscriptSource,
    ) -> some View {
        let store = rows
        return Toggle("Leave out of transcript and notes", isOn: Binding(
            get: { store.leftOut.contains(label) },
            set: { isOn in
                if isOn { store.leftOut.insert(label) } else { store.leftOut.remove(label) }
                if isOn { announce(Self.leaveOutHint(passages: store.passages(of: label, in: transcript))) }
            },
        ))
        .toggleStyle(.checkbox)
        .font(.caption)
        .accessibilityLabel("Leave \(label) out of transcript and notes")
        .accessibilityIdentifier(A11yID.leaveOut(label))
    }

    /// What a marked voice says, since the sample plays only one moment of it
    /// and words nobody was recognised in count to the nearest voice.
    static func leaveOutHint(passages: [String]) -> String {
        let consequence = "The recording stays as it is. After Confirm this cannot be undone. Skip keeps the voice."
        guard !passages.isEmpty else { return "Nothing in the transcript belongs to this voice. " + consequence }
        let openings = passages.prefix(2).map { passage in
            let words = passage.split(whereSeparator: \.isWhitespace)
            return "“" + words.prefix(8).joined(separator: " ") + (words.count > 8 ? "…”" : "”")
        }
        let count = passages.count == 1 ? "1 passage goes: " : "\(passages.count) passages go, such as "
        return count + openings.joined(separator: " and ") + ". " + consequence
    }

    /// A plain `TextField`, on purpose: it takes a fresh binding on every update,
    /// so nothing parked on the field can outlive the row's position (issue #700).
    /// Why it is no longer the `NSViewRepresentable` it once was: see issue #702.
    private func nameField(for label: String) -> some View {
        TextField("Name", text: nameBinding(for: label))
            .textFieldStyle(.roundedBorder)
            .accessibilityLabel("Name of \(label)")
            .accessibilityIdentifier(A11yID.speakerName(label))
    }

    /// Captures the row state rather than `self`: SwiftUI keeps the binding it
    /// handed the field until the next update, and capturing the view would
    /// keep that job's segments and embeddings alive with it.
    private func nameBinding(for label: String) -> Binding<String> {
        let store = rows
        return Binding(
            get: { store.names[label] ?? "" },
            set: { store.typed($0, for: label) },
        )
    }

    /// Live-filtered chip rows. Typing in the field shrinks both rows to names
    /// matching the query — typing IS the filter UI, no separate dropdown.
    /// Same name in multiple rows is allowed (legitimate in dual-track when
    /// M_ and R_ pick up the same speaker).
    @ViewBuilder
    private func suggestionChips(
        for speaker: (label: String, autoName: String?, speakingTime: Double),
        query: String,
    ) -> some View {
        participantChips(for: speaker.label, query: query)
        listedChips(for: speaker.label, query: query)
        knownChips(for: speaker, query: query)
    }

    @ViewBuilder
    private func participantChips(for label: String, query: String) -> some View {
        let participants = Self.filterByQuery(names: data.participants, query: query)
        if !participants.isEmpty {
            chipRow(names: participants, idPrefix: A11yID.participantNamePrefix) { use($0, for: label) }
        }
    }

    @ViewBuilder
    private func knownChips(
        for speaker: (label: String, autoName: String?, speakingTime: Double),
        query: String,
    ) -> some View {
        let known = Self.filterByQuery(names: knownNamesNotInParticipants, query: query)
        if !known.isEmpty {
            let ranked = Self.rankedKnownNames(
                known: known, autoName: speaker.autoName, participants: data.participants,
            )
            collapsibleChips(ranked, in: ChipList(
                title: "Known:", revision: data.revision, expanded: \.knownExpanded, chipID: A11yID.knownName,
                moreID: A11yID.knownMore, lessID: A11yID.knownLess,
            ), for: speaker.label, query: query)
        }
    }

    /// The people a program listed, without those already offered as participants.
    @ViewBuilder
    private func listedChips(for label: String, query: String) -> some View {
        let listed = Self.filterByQuery(names: listedNames, query: query)
        if let suggestions, !listed.isEmpty {
            collapsibleChips(listed, in: ChipList(
                title: "Listed by \(suggestions.source):", revision: suggestions.revision, expanded: \.listedExpanded,
                chipID: { A11yID.participantNamePrefix + $0 },
                moreID: A11yID.listedMore, lessID: A11yID.listedLess,
            ), for: label, query: query)
        }
    }

    private var listedNames: [String] {
        let participants = Set(data.participants.map { $0.lowercased() })
        return (suggestions?.participants ?? []).filter { !participants.contains($0.lowercased()) }
    }

    /// A row of chips that can be long, so it shows the first few.
    private struct ChipList {
        let title: String
        /// Of the voices the names are for.
        let revision: UUID
        let expanded: ReferenceWritableKeyPath<SpeakerNamingRowState, Set<String>>
        let chipID: (String) -> String
        let moreID: (String) -> String
        let lessID: (String) -> String
    }

    private func collapsibleChips(_ names: [String], in list: ChipList, for speaker: String, query: String) -> some View {
        let expanded = rows[keyPath: list.expanded].contains(speaker)
        // Don't bother with the Top-N cap once the user has typed: they're
        // already looking at a filtered short list.
        let limit = query.isEmpty ? Self.chipsCollapsedLimit : names.count
        let visible = expanded ? names : Array(names.prefix(limit))
        let hidden = names.count - visible.count

        return VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: list.title)
                .font(.caption)
                .foregroundStyle(.secondary)
            ChipFlowLayout(spacing: 4) {
                ForEach(visible, id: \.self) { name in
                    chipButton(label: name, identifier: list.chipID(name)) { rows.use(name, for: speaker, of: list.revision) }
                }
                if hidden > 0 {
                    chipMoreButton(label: "More (\(hidden))…", identifier: list.moreID(speaker)) {
                        rows[keyPath: list.expanded].insert(speaker)
                    }
                } else if expanded, names.count > Self.chipsCollapsedLimit {
                    chipMoreButton(label: "Less", identifier: list.lessID(speaker)) {
                        rows[keyPath: list.expanded].remove(speaker)
                    }
                }
            }
        }
    }

    /// Known speakers minus participants (avoids duplicate chips when a known
    /// speaker is also a meeting participant). Not minus the people a program
    /// lists: among a hundred of those, nobody would see whom the app knows.
    private var knownNamesNotInParticipants: [String] {
        let participantSet = Set(data.participants)
        return knownSpeakerNames.filter { !participantSet.contains($0) }
    }

    /// A click on a name, for the voices this view was made for.
    private func use(_ name: String, for label: String) {
        rows.use(name, for: label, of: data.revision)
    }

    private func chipRow(
        names: [String], idPrefix: String, onSelect: @escaping (String) -> Void,
    ) -> some View {
        ChipFlowLayout(spacing: 4) {
            ForEach(names, id: \.self) { name in
                chipButton(label: name, identifier: "\(idPrefix)\(name)") { onSelect(name) }
            }
        }
    }

    private func chipButton(
        label: String, identifier: String, action: @escaping () -> Void,
    ) -> some View {
        Button(label, action: action)
            .buttonStyle(.bordered)
            .controlSize(.small)
            .font(.caption)
            .accessibilityIdentifier(identifier)
    }

    private func chipMoreButton(
        label: String, identifier: String, action: @escaping () -> Void,
    ) -> some View {
        Button(label, action: action)
            .buttonStyle(.borderless)
            .controlSize(.small)
            .font(.caption)
            .accessibilityIdentifier(identifier)
    }

    /// Longest sample a play button plays, in seconds. Enough to recognize a
    /// voice (a judgement, not measured); a segment has no upper bound, and a
    /// monologue used to be read and played in full.
    private static let maxSampleDuration: TimeInterval = 15

    /// Play the start of a speaker's longest temporally-pure segment from the audio file.
    private func playSpeakerSnippet(label: String) {
        // Also when this speaker turns out to have no sample: the one still
        // playing is somebody else's.
        let wasPlaying = samples.playingLabel == label
        samples.stop()
        guard !wasPlaying else { return }

        // Pick the longest pure segment to avoid cross-voice contamination,
        // and play it from the speaker's own track where there is one.
        guard let chosen = Self.selectSampleSegment(for: label, in: data.segments) else { return }
        let sources = data.sampleSources(for: .init(
            start: chosen.start, end: min(chosen.end, chosen.start + Self.maxSampleDuration), speaker: chosen.speaker,
        ))
        let loadSample = sampleLoader

        samples.play(label) { loadSample(sources) }
    }

    /// Picks the longest-duration segment attributed to `label` so the
    /// playback snippet is the speaker's most representative sample.
    /// Returns nil when the speaker has no segments. Pure for testability —
    /// `SpeakerSamplePlayer` loads and plays what it picks.
    static func longestSegment(
        forSpeaker label: String,
        in segments: [PipelineQueue.SpeakerNamingData.Segment],
    ) -> PipelineQueue.SpeakerNamingData.Segment? {
        segments
            .filter { $0.speaker == label }
            .max { ($0.end - $0.start) < ($1.end - $1.start) }
    }

    private func confirm() {
        samples.stop()
        if let leavingOut = LeaveOutAnswer(leavingOut: rows.leftOut, names: currentMapping, of: data) {
            answer(.leavingOut(leavingOut))
        } else {
            answer(.confirmed(currentMapping))
        }
    }

    /// What a confirm would answer now.
    private var currentMapping: [String: String] {
        Self.buildSpeakerMapping(speakers: speakers, names: rows.names)
    }

    /// Whether a confirm would name anybody. A label as its own name is a
    /// declined suggestion.
    private var hasName: Bool {
        currentMapping.contains { $0.key != $0.value }
    }

    private var returnHint: String {
        openedByUser ? Self.nameHint : Self.returnHint
    }

    /// Plain Return, wherever the focus is in the dialog.
    private func returnPressed() {
        let confirms = if openedByUser {
            rows.returnKeyGate.returnPressedInOwnWindow(hasName: hasName)
        } else {
            rows.returnKeyGate.returnPressed(locked: keyboardGracePeriodActive)
        }
        if confirms { confirm() } else { announce(returnHint) }
    }

    /// Hand an answer over at most once per job (`NamingAnswerGate`).
    private func answer(_ result: PipelineQueue.SpeakerNamingResult) {
        answerGate.submit(jobID: data.jobID) { onAnswer(result) }
    }

    // MARK: - Pure Functions (testable without UI)

    /// Maps a [start, end] time range (seconds) to a clamped half-open sample range,
    /// rounding down to whole samples. Returns `nil` when the resulting range is
    /// empty (start >= end after clamping/conversion). Multiplies before truncation
    /// so fractional starts (e.g. 1.7s) preserve precision; the previous inline code
    /// did `Int(start) * sampleRate`, which discarded the sub-second offset and shifted
    /// playback by up to ~1s into a different speaker.
    nonisolated static func sampleRange(
        start: TimeInterval,
        end: TimeInterval,
        sampleRate: Int,
        totalSamples: Int,
    ) -> Range<Int>? {
        let startSample = max(0, Int(start * Double(sampleRate)))
        let endSample = min(totalSamples, Int(end * Double(sampleRate)))
        guard startSample < endSample else { return nil }
        return startSample ..< endSample
    }

    /// Picks the longest temporally-pure segment for `label`, falling back to
    /// `longestSegment` when no pure segment ≥ `minDuration` exists. A segment is
    /// "pure" when no other speaker has any segment overlapping the window
    /// `[c.start - purityWindow, c.end + purityWindow]`. Used to avoid
    /// cross-voice contamination in the speaker-naming dialog playback.
    static func selectSampleSegment(
        for label: String,
        in segments: [PipelineQueue.SpeakerNamingData.Segment],
        minDuration: TimeInterval = 1.5,
        purityWindow: TimeInterval = 0.5,
    ) -> PipelineQueue.SpeakerNamingData.Segment? {
        let own = segments.filter { $0.speaker == label }
        guard !own.isEmpty else { return nil }
        let others = segments.filter { $0.speaker != label }
        let pure = own
            .filter { c in
                (c.end - c.start) >= minDuration
                    && !others.contains { $0.start < c.end + purityWindow && c.start - purityWindow < $0.end }
            }
            .max { ($0.end - $0.start) < ($1.end - $1.start) }
        return pure ?? longestSegment(forSpeaker: label, in: segments)
    }

    /// Computes the initial text field contents from the speaker auto-name
    /// mappings, keyed by speaker label. Labels are `data.mapping`'s keys and so
    /// unique by construction; first wins rather than trapping if that changes.
    static func computeInitialNames(
        speakers: [(label: String, autoName: String?, speakingTime: Double)],
    ) -> [String: String] {
        Dictionary(speakers.map { ($0.label, $0.autoName ?? "") }) { first, _ in first }
    }

    /// Filter names against the user's current input. Empty query → unchanged.
    /// Non-empty → prefix-of-any-token matches first, then contains-substring,
    /// both case-insensitive, stable within each tier.
    static func filterByQuery(names: [String], query: String) -> [String] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return names }
        let needle = trimmed.lowercased()
        var prefix: [String] = []
        var contains: [String] = []
        for name in names {
            let lower = name.lowercased()
            if lower.split(separator: " ").contains(where: { $0.hasPrefix(needle) }) {
                prefix.append(name)
            } else if lower.contains(needle) {
                contains.append(name)
            }
        }
        return prefix + contains
    }

    private enum NameRelevance: Int, Comparable {
        case autoNameMatch = 0
        case participantMatch = 1
        case other = 2
        static func < (lhs: Self, rhs: Self) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    /// Sort known names by relevance for the "Known:" chips:
    /// 1. First-token matches the auto-name (case-insensitive).
    /// 2. First-token matches a meeting participant.
    /// 3. Remaining names in input order.
    /// Stable within each tier.
    static func rankedKnownNames(
        known: [String], autoName: String?, participants: [String],
    ) -> [String] {
        let autoToken = (autoName.map(firstToken) ?? "").lowercased()
        let participantTokens = Set(
            participants.map { firstToken($0).lowercased() }.filter { !$0.isEmpty },
        )

        func relevance(of name: String) -> NameRelevance {
            let token = firstToken(name).lowercased()
            if !autoToken.isEmpty, token == autoToken { return .autoNameMatch }
            if participantTokens.contains(token) { return .participantMatch }
            return .other
        }

        return known.enumerated()
            .map { (offset: $0.offset, relevance: relevance(of: $0.element), name: $0.element) }
            .sorted { lhs, rhs in
                if lhs.relevance != rhs.relevance { return lhs.relevance < rhs.relevance }
                return lhs.offset < rhs.offset
            }
            .map(\.name)
    }

    private static func firstToken(_ name: String) -> String {
        name.split(separator: " ").first.map(String.init) ?? name
    }

    /// Builds the speaker label → user-entered name mapping, skipping empty names
    /// and speakers with no entry in `names`. An emptied field that had a
    /// suggestion is not skipped: a label left out keeps its suggested name
    /// (the same contract as `POST /v1/jobs/<id>/naming`), so the label is
    /// mapped to itself, which declines it.
    static func buildSpeakerMapping(
        speakers: [(label: String, autoName: String?, speakingTime: Double)],
        names: [String: String],
    ) -> [String: String] {
        var mapping: [String: String] = [:]
        for speaker in speakers {
            guard let entry = names[speaker.label] else { continue }
            let name = entry.trimmingCharacters(in: .whitespaces)
            if !name.isEmpty {
                mapping[speaker.label] = name
            } else if speaker.autoName != nil {
                mapping[speaker.label] = speaker.label
            }
        }
        return mapping
    }
}

/// Keeps the content at least `width` wide without capping what the content
/// itself needs. A `.frame(minWidth:)` around the content cannot do this: asked
/// for its minimum, it answers its own `minWidth` even when a child is fixed
/// wider, so the window could shrink below that child and squeeze it (issue
/// #1056). A zero-height sibling of that width sets the floor instead, and the
/// stack is as wide as the wider of the two.
private struct WidthFloor: ViewModifier {
    let width: CGFloat

    func body(content: Content) -> some View {
        ZStack(alignment: .top) {
            Color.clear.frame(width: width, height: 0)
            content
        }
    }
}

/// Layout that arranges its children left-to-right and wraps to a new row when
/// the row width is exhausted. Used for the suggestion-chip rows in
/// `SpeakerNamingView`, where a fixed-width HStack would either overflow or
/// truncate button labels when the speaker DB grows large.
struct ChipFlowLayout: Layout {
    var spacing: CGFloat = 4

    /// Subview intrinsic sizes are cached so `sizeThatFits` and
    /// `placeSubviews` don't each re-query every child per layout pass.
    typealias Cache = [CGSize]

    func makeCache(subviews: Subviews) -> Cache {
        subviews.map { $0.sizeThatFits(.unspecified) }
    }

    func updateCache(_ cache: inout Cache, subviews: Subviews) {
        cache = subviews.map { $0.sizeThatFits(.unspecified) }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews _: Subviews, cache: inout Cache) -> CGSize {
        let containerWidth = proposal.width ?? .infinity
        return Self.computeLayout(
            sizes: cache, containerWidth: containerWidth, spacing: spacing,
        ).totalSize
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        let result = Self.computeLayout(
            sizes: cache, containerWidth: bounds.width, spacing: spacing,
        )
        for (index, sv) in subviews.enumerated() {
            let pos = result.positions[index]
            sv.place(
                at: CGPoint(x: bounds.minX + pos.x, y: bounds.minY + pos.y),
                proposal: ProposedViewSize(cache[index]),
            )
        }
    }

    /// Pure layout calculation — extracted so the wrapping logic can be
    /// covered by unit tests without a SwiftUI host.
    static func computeLayout(
        sizes: [CGSize], containerWidth: CGFloat, spacing: CGFloat,
    ) -> (totalSize: CGSize, positions: [CGPoint]) {
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var maxWidth: CGFloat = 0
        var positions: [CGPoint] = []
        positions.reserveCapacity(sizes.count)

        for size in sizes {
            if x > 0, x + size.width > containerWidth {
                y += rowHeight + spacing
                x = 0
                rowHeight = 0
            }
            positions.append(CGPoint(x: x, y: y))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            maxWidth = max(maxWidth, x - spacing)
        }
        // Report the actual content width (capped at the container) so unconstrained
        // parents (proposal == .infinity) don't get an infinite frame.
        let width = sizes.isEmpty ? 0 : min(maxWidth, containerWidth)
        let height = sizes.isEmpty ? 0 : y + rowHeight
        return (totalSize: CGSize(width: width, height: height), positions: positions)
    }
}
