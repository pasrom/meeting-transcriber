import AppKit
import Audio
import Core
import Pipeline
import SpeechProcessing
import SwiftUI
import UniformTypeIdentifiers

/// Three-stage sheet that seeds `speakers.json` from an existing audio file:
/// 1. Pick file → 2. Diarize → 3. Name speakers (reuses `SpeakerNamingView`)
/// → persists embeddings via the same path as a real meeting.
///
/// Engine-independent: never touches the ASR pipeline, only the FluidAudio
/// diarization side.
struct VoiceEnrollmentView: View {
    let matcher: SpeakerMatcher
    let diarizerFactory: () -> any DiarizationProvider
    let onClose: () -> Void

    @State private var stage: Stage
    @State private var diarizeStart: Date?
    @State private var elapsed: TimeInterval = 0
    @State private var elapsedTimer: Task<Void, Never>?
    @State private var diarizationTask: Task<Void, Never>?

    init(
        matcher: SpeakerMatcher,
        diarizerFactory: @escaping () -> any DiarizationProvider,
        onClose: @escaping () -> Void,
        initialStage: Stage = .pickFile,
    ) {
        self.matcher = matcher
        self.diarizerFactory = diarizerFactory
        self.onClose = onClose
        _stage = State(initialValue: initialStage)
    }

    enum Stage {
        case pickFile
        case diarizing(URL)
        /// Snapshot of everything the naming stage needs — computed once on
        /// entry, NOT re-derived inside the view body on every render.
        case naming(NamingPayload)
        /// `notice` explains confirmed names that were not stored.
        case done(savedNames: [String], notice: String?)
        case error(String)
    }

    struct NamingPayload {
        let url: URL
        let diarization: DiarizationResult
        let namingData: PipelineQueue.SpeakerNamingData
        let knownNames: [String]
        let speakerCount: Int
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Add Voice from Recording").font(.title2).bold()
                Spacer()
                Button("Cancel", role: .cancel) { onClose() }
                    .keyboardShortcut(.cancelAction)
            }

            Divider()

            switch stage {
            case .pickFile: pickFileBody
            case let .diarizing(url): diarizingBody(url: url)
            case let .naming(payload): namingBody(payload: payload)
            case let .done(names, notice): doneBody(savedNames: names, notice: notice)
            case let .error(message): errorBody(message: message)
            }
        }
        .padding(20)
        .frame(minWidth: 600, minHeight: 420)
        .onDisappear {
            diarizationTask?.cancel()
            stopElapsedTimer()
        }
    }

    // MARK: - Stage views

    private var pickFileBody: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Pick an audio file with the speaker(s) you want to enroll.")
                .foregroundStyle(.secondary)
            HStack {
                Button("Choose File…") { pickFile(initialDirectory: nil) }
                Button("Browse Past Recordings…") {
                    pickFile(initialDirectory: AppPaths.recordingsDir)
                }
            }
            Text(
                "The app finds the speakers in the file and you name them. "
                    + "Their voices are then recognized in later meetings.",
            )
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    private func diarizingBody(url: URL) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Diarizing \(url.lastPathComponent)…").font(.headline)
            HStack {
                ProgressView()
                Text(String(format: "%.0f s elapsed", elapsed))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func namingBody(payload: NamingPayload) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Found \(payload.speakerCount) speaker\(payload.speakerCount == 1 ? "" : "s") in \(payload.url.lastPathComponent)")
                .font(.caption)
                .foregroundStyle(.secondary)

            SpeakerNamingView(
                data: payload.namingData,
                knownSpeakerNames: payload.knownNames,
                // No mode picker here, but a re-run diarizes with the same
                // factory, in the Settings mode, which can be Sortformer or
                // Nemotron 3: the range menus follow it. The factory only
                // stores its arguments, so reading its mode is cheap.
                fixedRerunMode: diarizerFactory().mode,
                // Enrollment flow is user-initiated from Settings — no focus-steal
                // mid-keystroke from another app, so the keyboard-grace gate (which
                // protects the post-meeting dialog) isn't needed here and would just
                // feel sluggish.
                gracePeriod: 0,
                openedByUser: true,
            ) { result in
                switch VoiceEnrollmentLogic.handleNamingResult(
                    result, payload: payload, matcher: matcher,
                ) {
                case let .stage(next): stage = next
                case let .rerun(url, speakers): startDiarization(url: url, speakers: speakers)
                }
            }
            .fittingLimitedHeight()
        }
    }

    private func doneBody(savedNames: [String], notice: String?) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Enrolled \(savedNames.count) speaker\(savedNames.count == 1 ? "" : "s")")
                .font(.headline)
            if !savedNames.isEmpty {
                Text(savedNames.joined(separator: ", "))
                    .foregroundStyle(.secondary)
            }
            if let notice {
                Text(notice)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Done") { onClose() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        // The Return that confirmed the names is often still down, and its
        // repeats would press Done before anybody has read this. The monitor
        // reports only a new press.
        .background(NamingInputMonitor { input in
            if input == .returnKey { onClose() }
        })
    }

    private func errorBody(message: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Enrollment failed").font(.headline).foregroundStyle(.red)
            Text(message).foregroundStyle(.secondary)
            HStack {
                Button("Try Again") { stage = .pickFile }
                Spacer()
                Button("Close") { onClose() }
            }
        }
    }

    // MARK: - Actions

    /// Builds the configured file panel from `make`. Split out of `pickFile` so a
    /// test can assert it on a stand-in: a real `NSOpenPanel` under a
    /// `CFFIXED_USER_HOME` with `//` in it starts a panel service that grows by
    /// gigabytes (#1024).
    static func makeFilePanel<P: FilePanelSettings>(_ make: () -> P) -> P {
        let panel = make()
        panel.allowedContentTypes = AudioImportTypes.enrollmentTypes
        panel.allowsMultipleSelection = false
        return panel
    }

    private func pickFile(initialDirectory: URL?) {
        let panel = Self.makeFilePanel { NSOpenPanel() }
        if let initialDirectory {
            try? FileManager.default.createDirectory(
                at: initialDirectory, withIntermediateDirectories: true,
            )
            panel.directoryURL = initialDirectory
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        startDiarization(url: url, speakers: .auto)
    }

    private func startDiarization(url: URL, speakers: SpeakerCountRange) {
        stage = .diarizing(url)
        diarizeStart = Date()
        elapsed = 0
        startElapsedTimer()
        diarizationTask?.cancel()
        diarizationTask = Task {
            do {
                let result = try await diarizerFactory().run(
                    audioPath: url, speakers: speakers, meetingTitle: url.lastPathComponent,
                )
                guard !Task.isCancelled else { return }
                stopElapsedTimer()
                if result.segments.isEmpty {
                    stage = .error("No speakers detected in this recording.")
                } else {
                    stage = .naming(VoiceEnrollmentLogic.buildNamingPayload(
                        url: url, diarization: result, matcher: matcher,
                    ))
                }
            } catch is CancellationError {
                // sheet dismissed mid-diarization; nothing to do
            } catch {
                guard !Task.isCancelled else { return }
                stopElapsedTimer()
                stage = .error(error.localizedDescription)
            }
        }
    }

    // MARK: - Elapsed timer

    private func startElapsedTimer() {
        elapsedTimer?.cancel()
        elapsedTimer = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                if let start = diarizeStart {
                    elapsed = Date().timeIntervalSince(start)
                }
            }
        }
    }

    private func stopElapsedTimer() {
        elapsedTimer?.cancel()
        elapsedTimer = nil
    }
}

// MARK: - Pure logic (testable without SwiftUI)

/// Pure functions backing `VoiceEnrollmentView`. Separating them out keeps
/// the view's mutating helpers `private` and lets tests assert on the
/// computed outcome instead of poking at `@State`.
enum VoiceEnrollmentLogic {
    /// Outcome of consuming a `SpeakerNamingResult`: either a direct stage
    /// transition, or a request to re-run diarization with a speaker range.
    /// The view turns the `.rerun` case into an async Task; the logic itself
    /// stays synchronous and side-effect-free apart from `matcher.updateDB`.
    enum Outcome {
        case stage(VoiceEnrollmentView.Stage)
        case rerun(url: URL, speakers: SpeakerCountRange)
    }

    static func handleNamingResult(
        _ result: PipelineQueue.SpeakerNamingResult,
        payload: VoiceEnrollmentView.NamingPayload,
        matcher: SpeakerMatcher,
    ) -> Outcome {
        switch result {
        case let .confirmed(mapping):
            guard let embeddings = payload.diarization.embeddings else {
                return .stage(.error("Diarization produced no embeddings; cannot enroll."))
            }
            let outcome = matcher.updateDB(
                mapping: mapping,
                embeddings: embeddings,
                speakingTimes: payload.diarization.speakingTimes,
            )
            // Only what reached the DB: a name whose sample was unusable, or a
            // DB that could not be written, must not read as enrolled.
            let confirmed = Set(mapping.compactMap { label, name in
                name.isEmpty || name == label ? nil : name
            })
            return .stage(.done(savedNames: outcome.stored, notice: notice(for: outcome, confirmed: confirmed)))

        // An enrollment has no transcript, so the dialog offers no voice to
        // leave out of one.
        case .skipped, .leavingOut:
            return .stage(.done(savedNames: [], notice: nil))

        case let .rerun(speakers):
            return .rerun(url: payload.url, speakers: speakers)

        case let .rerunWithMode(_, speakers):
            // Voice-enrollment flow re-runs against a single fixed audio
            // file; the mode override case carries the same speaker-count
            // semantics. The enrollment helper doesn't expose mode toggling,
            // so the mode component is ignored here.
            return .rerun(url: payload.url, speakers: speakers)
        }
    }

    /// Why `confirmed` names are missing from the enrolled list, or nil when
    /// nothing is missing. A name is missing with the DB saved when its sample
    /// had a NaN/Inf embedding or none at all; both mean the clip gave the
    /// diarizer too little of that voice.
    static func notice(for outcome: SpeakerMatcher.ConfirmationOutcome, confirmed: Set<String>) -> String? {
        switch outcome.persistence {
        case .dbUnavailable:
            return "Nothing was saved: the existing voice profiles could not be read, "
                + "so they were left unchanged."

        case .writeFailed:
            return "Nothing was saved: writing the voice profiles failed."

        case .saved:
            let missing = confirmed.subtracting(outcome.stored).sorted()
            guard !missing.isEmpty else { return nil }
            return "No usable voice sample for \(missing.joined(separator: ", ")): "
                + "the clip is too short or too quiet. Try a longer clip of them speaking."
        }
    }

    static func buildNamingPayload(
        url: URL,
        diarization: DiarizationResult,
        matcher: SpeakerMatcher,
    ) -> VoiceEnrollmentView.NamingPayload {
        let knownNames = matcher.allSpeakerNames()
        // Pre-fill auto-name suggestions by running a match against the
        // existing DB. Same flow as a real meeting.
        let autoNames = diarization.embeddings.map { matcher.match(embeddings: $0) } ?? [:]
        let mapping = autoNames.isEmpty
            ? Dictionary(uniqueKeysWithValues: diarization.speakingTimes.keys.map { ($0, $0) })
            : autoNames
        let data = PipelineQueue.SpeakerNamingData(
            jobID: UUID(),
            meetingTitle: url.lastPathComponent,
            mapping: mapping,
            speakingTimes: diarization.speakingTimes,
            embeddings: diarization.embeddings ?? [:],
            audioPath: url,
            segments: diarization.segments.map { seg in
                PipelineQueue.SpeakerNamingData.Segment(
                    start: seg.start, end: seg.end, speaker: seg.speaker,
                )
            },
            participants: [],
            isDualSource: false,
        )
        let speakerCount = Set(diarization.segments.map(\.speaker)).count
        return VoiceEnrollmentView.NamingPayload(
            url: url,
            diarization: diarization,
            namingData: data,
            knownNames: knownNames,
            speakerCount: speakerCount,
        )
    }
}

/// The `NSOpenPanel` settings `VoiceEnrollmentView` applies.
@MainActor
protocol FilePanelSettings: AnyObject {
    var allowedContentTypes: [UTType] { get set }
    var allowsMultipleSelection: Bool { get set }
}

extension NSOpenPanel: FilePanelSettings {}
