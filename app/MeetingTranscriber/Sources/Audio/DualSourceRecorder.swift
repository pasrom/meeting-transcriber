// swiftlint:disable file_length - at the 600-line cap before `import Core` was added for the
// module cut; splitting the file is a move, which belongs in a change of its own.
import AudioTapLib

// `@preconcurrency`: AVFoundation types lack Sendable annotations —
// same gap as AudioMixer.swift; preemptively guarded.
@preconcurrency import AVFoundation
import Core
import Foundation
import os.log

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "DualSourceRecorder")

/// Orchestrates app audio capture (via AudioTapLib) + mic recording, then mixes.
@MainActor
@Observable
package class DualSourceRecorder: RecordingProvider {
    /// The session capturing right now, nil between recordings. Held as the `AudioCapturing` role,
    /// which removes the `@available` gate the old type-erased `AnyObject` storage worked around.
    private var captureSession: (any AudioCapturing)?
    package private(set) var isRecording = false
    private(set) var recordingStartDate: Date = .distantPast
    private var startTimestamp: String?
    @ObservationIgnored private var context: RecordingContext?
    @ObservationIgnored private var micDelay: TimeInterval?
    @ObservationIgnored private var stopped = LastRecordingCapture() // polled, never observed

    package var appLevelDBFS: Double {
        captureSession?.appLevelDBFS ?? -120
    }

    package var micLevelDBFS: Double {
        captureSession?.micLevelDBFS ?? -120
    }

    package var appSignalAges: ChannelSignalAges {
        captureSession?.appSignalAges ?? .unknown
    }

    package var micSignalAges: ChannelSignalAges {
        captureSession?.micSignalAges ?? .unknown
    }

    package var appCaptureGaveUp: Bool {
        captureSession?.appCaptureGaveUp ?? false
    }

    /// After the stop the stopped session's flag, until the next start, so the stop's report
    /// still counts a give-up no level poll saw (`ChannelHealthController.recorderStopped`).
    package var micCaptureGaveUp: Bool {
        captureSession?.micCaptureGaveUp ?? stopped.micGaveUp
    }

    package var appCaptureStartFailure: AppStartFailure? {
        captureSession?.appCaptureStartFailure
    }

    package var micCaptureStartTimedOut: Bool {
        captureSession?.micCaptureStartTimedOut ?? false
    }

    package var appSilentTrackWatchdogGaveUp: Bool {
        captureSession?.appSilentTrackWatchdogGaveUp ?? false
    }

    package var micDeliveryUnrecovered: Bool {
        captureSession?.micDeliveryUnrecovered ?? false
    }

    package var appWriteFailure: TrackWriteFailure? {
        captureSession?.appWriteFailure
    }

    package var micWriteFailure: TrackWriteFailure? {
        captureSession?.micWriteFailure
    }

    package var appCarriesOnlyNoiseFloor: Bool {
        captureSession?.appCarriesOnlyNoiseFloor ?? false
    }

    package var otherAppInCall: String? {
        captureSession?.appUntappedCalls.lazy
            .compactMap { $0.appName ?? CallAudioProcess.appNames(carriedBy: $0.bundleID) }.first
    }

    package var micEnteredRawArrayState: Bool {
        captureSession?.micEnteredRawArrayState ?? false
    }

    package var micOnRawArray: Bool {
        captureSession?.micOnRawArray ?? false
    }

    package var micRawArrayBoosted: Bool {
        captureSession?.micRawArrayBoosted ?? false
    }

    package var micCaptureStall: MicCaptureStall {
        captureSession?.micCaptureStall ?? MicCaptureStall()
    }

    /// Kept past the stop like `micCaptureGaveUp`, for the same report.
    package var captureEvents: CaptureEventLogSnapshot {
        captureSession?.captureEvents ?? stopped.events
    }

    package var captureEventsVersion: Int {
        captureSession?.captureEventsVersion ?? stopped.events.version
    }

    /// Requested app-audio capture format (what the CATap aggregate device is
    /// asked for). The device may renegotiate to another rate/channel count
    /// mid-session; `AppAudioCapture` resamples every buffer to 16 kHz mono in
    /// the IOProc regardless, so the written file — and crash recovery — are
    /// always at the speech target rate, not this one.
    package nonisolated static let defaultRecordRate = 48000
    package nonisolated static let defaultAppChannels = 2

    private let recordRate = DualSourceRecorder.defaultRecordRate
    private let targetRate = AudioConstants.targetSampleRate
    private let appChannels = DualSourceRecorder.defaultAppChannels

    /// The staging directory every other consumer reads independently: the
    /// janitor, crash recovery, the orphan scan and `AudioPersistencePolicy`
    /// all resolve `AppPaths.recordingsDir` for themselves. Named rather than
    /// inlined as a default argument so a test can pin the two together.
    static let defaultRecordingsDir = AppPaths.recordingsDir

    /// Where this recorder stages its tracks.
    ///
    /// Injectable so a test can drive a whole recording without writing into
    /// the production staging directory. **Only a test may inject one:** the
    /// consumers above are not part of this seam, so a production recorder
    /// staging anywhere else would write markers and tracks that no recovery,
    /// no janitor and no orphan scan ever looks at, and whose finished mix
    /// `AudioPersistencePolicy` would misread as a user-picked import.
    private let recordingsDir: URL

    /// Builds the capture session each recording runs on. Same injection
    /// `WatchingController` already makes one level up with `makeRecorder`.
    private let makeCaptureSession: CaptureSessionFactory

    /// Which processes a recording of an app taps; injectable so a test can
    /// hand it a selection that left helpers out.
    private let selectTapPIDs: @MainActor (pid_t) -> ChromiumHelperFilter.Selection

    /// The defaults wrap the statics in closures rather than naming them: a
    /// bare reference to a static declared in another file compiles here and then
    /// fails to link.
    package init(
        recordingsDir: URL = DualSourceRecorder.defaultRecordingsDir,
        makeCaptureSession: @escaping CaptureSessionFactory = { LiveCaptureSession.make($0) },
        selectTapPIDs: @escaping @MainActor (pid_t) -> ChromiumHelperFilter.Selection = { rootPID in
            DualSourceRecorder.resolveTapPIDs(rootPID: rootPID)
        },
    ) {
        self.recordingsDir = recordingsDir
        self.makeCaptureSession = makeCaptureSession
        self.selectTapPIDs = selectTapPIDs
    }

    /// Remove raw app temp files (current or legacy suffix) nobody needs any
    /// more: one without a single sample, and one whose recording has its mix
    /// (`hasItsMix`).
    /// Run AFTER `recoverCrashedRecordings`, which consumes the ones it can mix.
    ///
    /// Any other temp stays, however old and however often its recovery has
    /// failed. It is the only copy of the far end of a call, and nothing here
    /// can tell a disk that is still full from a temp that can never be mixed,
    /// so neither an age nor a count of attempts may decide. It does not go
    /// unnoticed: `recoverCrashedRecordings` reports it once per launch.
    ///
    /// `minAge` skips a temp still being written by an in-progress recording
    /// (recent mtime). This runs in the launch queue-build Task, which a
    /// watch-start fires immediately before the loop may begin a new recording;
    /// without the guard an unconditional delete could race a live temp and
    /// silently drop its app track. Same guard as `recoverCrashedRecordings`.
    package nonisolated static func cleanupTempFiles(
        recordingsDir: URL,
        minAge: TimeInterval = 30,
        reapMarkersWrittenBefore: Date? = nil,
        now: Date = Date(),
    ) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: recordingsDir,
            includingPropertiesForKeys: nil,
        ) else { return }
        let cutoff = now.addingTimeInterval(-minAge)
        let markerCutoff = reapMarkersWrittenBefore ?? launchedAt

        for file in entries {
            guard let stem = RecordingFileSuffix.stripAppRaw(from: file.lastPathComponent) else { continue }
            if let mtime = (try? fm.attributesOfItem(atPath: file.path)[.modificationDate]) as? Date,
               mtime > cutoff { continue }
            // Old and even empty, while the audio for it waits in this process.
            if UnfinishedTrack.includes(file) { continue }
            guard !holdsSamples(file) || hasItsMix(stem: stem, in: recordingsDir) else { continue }
            try? fm.removeItem(at: file)
            logger.info("Removed orphaned temp file: \(file.lastPathComponent)")
        }
        removeStaleMixStaging(in: entries, olderThan: cutoff)
        removeSidecarsWithoutAudio(in: entries, olderThan: cutoff)

        // Markers whose recording can never be rescued. A start that threw
        // before capture opened leaves one with no tracks at all; a track that
        // never received a buffer is a bare header. Either way recovery fails
        // on that stem at every launch and every watch-start, warning each
        // time, and nothing else deletes a marker — so without this pass they
        // are permanent.
        //
        // The guard is "written before this process existed", NOT the `minAge`
        // window pass 1 uses, because the two files age differently: a raw temp
        // is touched on every buffer, so a live one is always fresh, while a
        // marker is written at the start, when the participants and the offset
        // are known, and then not until the stop. Its age is close to the
        // recording's length, so any window at all eventually expires under a
        // recording that is still running — and a mic wedged mid-capture (the
        // issue #588 shape) delivers no buffers, leaving a bare-header track
        // that reads as nothing worth keeping. Reaping there would strand the
        // recording for good: once the marker is gone a later crash leaves a
        // lone `_mic.wav`, which is invisible to crash recovery AND to the
        // orphan scan, which only takes paired groups. This pass also runs on
        // every watch-start, behind a re-mix that can take minutes, so "the
        // recording only just began" is not a bound that holds.
        for file in entries {
            guard let stem = RecordingFileSuffix.stripInProgress(from: file.lastPathComponent),
                  let written = (try? fm.attributesOfItem(atPath: file.path)[.modificationDate]) as? Date,
                  written < markerCutoff,
                  !isStillRescuable(stem: stem, in: recordingsDir) else { continue }
            try? fm.removeItem(at: file)
            logger.info("Removed marker for a recording that captured nothing: \(file.lastPathComponent)")
        }
    }

    /// When this process started, as the kernel records it. Anchors the marker
    /// reaping above: a marker this process wrote is necessarily younger, so
    /// its own live recording can never be reaped, however long it runs. A
    /// lazily-initialised `Date()` would not do — nothing guarantees it is
    /// touched before the first `start()`. Unreadable resolves to the distant
    /// past, which reaps nothing at all: leaving a stale marker costs a warning
    /// per launch, reaping a live one costs the recording. The staging recovery
    /// spares the unfinished owner-only writes of this process the same way.
    package nonisolated static let launchedAt: Date = {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return .distantPast }
        let started = info.kp_proc.p_starttime
        return Date(timeIntervalSince1970: Double(started.tv_sec) + Double(started.tv_usec) / 1_000_000)
    }()

    /// Size of a track that never received a buffer. Measured, not assumed:
    /// `AVAudioFile` pads its header with a JUNK chunk to a 4 KB boundary, so
    /// a mic file this app opened and closed empty is exactly this large, not
    /// the canonical 44 bytes a hand-built WAV header would be. Anything
    /// carrying audio is larger; the blind spot is a foreign 44-byte-header file
    /// holding under 4 KB of PCM, a tenth of a second nobody would want rescued.
    nonisolated private static let emptyTrackBytes = 4096

    /// Whether a later recovery pass could still rescue this stem: no mix that
    /// holds it (`hasItsMix`), and either a raw app temp or a mic track with PCM
    /// past its header. A stem that already has its mix is finished whatever its
    /// marker says, and leaving that marker would turn into a false crash the
    /// moment the finished job moves the mix into the output folder.
    ///
    /// Size is the test, not readability: an unfinalized header reads as zero
    /// frames while its PCM is intact, so probing readability here would reap
    /// the marker of a recording that is entirely rescuable. The cost of the
    /// cruder test is that a large unreadable track keeps its marker and warns
    /// once per launch, which is the direction to err in.
    ///
    /// The rejected empty track is left on disk. It is not user-visible (this
    /// is the app's staging directory), so it is 4 KB of litter rather than
    /// something to explain, and deleting audio files here is a far worse
    /// failure mode than keeping them.
    nonisolated private static func isStillRescuable(stem: String, in dir: URL) -> Bool {
        guard !hasItsMix(stem: stem, in: dir) else { return false }
        return crashedTemp(stem: stem, in: dir) != nil || holdsAudio(stem: stem, in: dir)
    }

    /// How much shorter than its raw app temp a mix may be, in seconds. A mix
    /// is never shorter than its app track, whatever the microphone did; this
    /// is for the rounding when a temp of an older version is resampled.
    nonisolated private static let mixLengthTolerance: TimeInterval = 0.1

    /// Whether this stem has a mix that holds its recording. A mix is renamed
    /// into place only when it is complete, but nothing forces its content to
    /// the disk first, so a power cut can leave an empty or cut one under the
    /// final name, and older versions did not check what they had written.
    ///
    /// The raw app temp is what such a mix is measured by, in seconds because
    /// the two have different formats. Without a temp there is nothing better
    /// than the mix, so it counts as it is: made again it would have the
    /// microphone alone. The rate of an older temp is the one the recovery
    /// assumes, since nothing else is known of it.
    package nonisolated static func hasItsMix(stem: String, in dir: URL) -> Bool {
        let mix = dir.appendingPathComponent(stem + RecordingFileSuffix.mix)
        guard FileManager.default.fileExists(atPath: mix.path) else { return false }
        guard let temp = crashedTemp(stem: stem, in: dir), holdsSamples(temp.url) else { return true }
        guard let seconds = AudioMixer.duration(of: mix), seconds > 0 else { return false }
        let samplesPerSecond = temp.isLegacy ? defaultRecordRate * defaultAppChannels : AudioConstants.targetSampleRate
        let recorded = Double(fileSize(temp.url) / MemoryLayout<Float>.size) / Double(samplesPerSecond)
        return seconds + mixLengthTolerance >= recorded
    }

    /// Whether any track of this stem has something in it, by the same test of
    /// the size.
    nonisolated private static func holdsAudio(stem: String, in dir: URL) -> Bool {
        if let temp = crashedTemp(stem: stem, in: dir), holdsSamples(temp.url) { return true }
        return fileSize(dir.appendingPathComponent(stem + RecordingFileSuffix.mic)) > emptyTrackBytes
    }

    /// Whether a raw app temp holds a whole sample.
    nonisolated private static func holdsSamples(_ temp: URL) -> Bool {
        fileSize(temp) >= MemoryLayout<Float>.size
    }

    nonisolated private static func fileSize(_ url: URL) -> Int {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
    }

    // MARK: - Crash recovery (#379 durability, part 3)

    /// Stems of recordings whose writer was killed mid-capture: a leftover raw
    /// app temp (current or legacy suffix) or in-progress marker with no
    /// matching `_mix.wav`. In the normal flow both are deleted once the mix
    /// exists, so a surviving one means the stop never ran or did not finish.
    /// Pure: operates on filenames only, so the caller leaves out a mix that
    /// does not hold its recording.
    nonisolated static func crashedRecordingStems(in filenames: [String]) -> [String] {
        let mixStems = Set(filenames.compactMap { name -> String? in
            name.hasSuffix(RecordingFileSuffix.mix)
                ? String(name.dropLast(RecordingFileSuffix.mix.count)) : nil
        })
        var seen = Set<String>()
        var stems: [String] = []
        for name in filenames {
            // Either signal identifies a crash, and a dual-source one leaves
            // both, so the `seen` set keeps such a stem from being reported
            // twice. Nothing else counts: see `RecordingFileSuffix.inProgress`
            // for why a lone mic track must never be read as an interruption.
            guard let stem = RecordingFileSuffix.stripAppRaw(from: name)
                ?? RecordingFileSuffix.stripInProgress(from: name) else { continue }
            guard !mixStems.contains(stem), seen.insert(stem).inserted else { continue }
            stems.append(stem)
        }
        return stems
    }

    /// Path of the in-progress marker for one recording.
    nonisolated static func inProgressMarker(stem: String, in dir: URL) -> URL {
        dir.appendingPathComponent(stem + RecordingFileSuffix.inProgress)
    }

    /// Locate a crashed stem's surviving temp, current format first. Returns
    /// the URL and whether it is the legacy (raw device-rate stereo) format —
    /// the temp is headerless, so the suffix is the only format marker.
    nonisolated private static func crashedTemp(stem: String, in dir: URL) -> (url: URL, isLegacy: Bool)? {
        for suffix in RecordingFileSuffix.appRawAny {
            let url = dir.appendingPathComponent(stem + suffix)
            if FileManager.default.fileExists(atPath: url.path) {
                return (url, suffix == RecordingFileSuffix.legacyAppRaw)
            }
        }
        return nil
    }

    /// Re-mix one crashed recording's surviving app track (+ mic, if present)
    /// into a `_mix.wav`, reusing the normal `buildRecording` path. A current
    /// temp is already 16 kHz mono float (`AppAudioCapture` resamples in the
    /// IOProc) and is read at the target rate; a legacy temp from a pre-upgrade
    /// version holds raw device-rate stereo and gets the pre-resampler
    /// interpretation (device rate/channels + buildRecording's mic-duration
    /// rate cross-check). The mic WAV header is repaired first (a crash leaves
    /// it unfinalized). What the marker says the recording is about goes into a
    /// recording sidecar beside the mix, where the orphan scan reads it, also
    /// for a recording with one track: its title is lost otherwise. It is
    /// written before the mix takes its name, since a mix ends the recovery
    /// for good; one left without a mix is replaced by the next attempt. The
    /// offset between the tracks comes from the marker too. Without it (an
    /// older marker, or a crash within a moment of the later track's first
    /// buffer) both are mixed from their file starts, which is off by as long
    /// as the app stayed silent at first.
    @discardableResult
    nonisolated static func recoverCrashedRecording(stem: String, in recDir: URL) throws -> URL {
        // A stem another recovery has already mixed is done. Its raw app temp
        // is gone by then, so what is left looks like a microphone-only
        // recording, and rebuilding it would rename a microphone-only mix
        // over the complete one.
        if hasItsMix(stem: stem, in: recDir) { return recDir.appendingPathComponent(stem + RecordingFileSuffix.mix) }
        let temp = crashedTemp(stem: stem, in: recDir)
        let micWav = recDir.appendingPathComponent(stem + RecordingFileSuffix.mic)
        let hasMic = FileManager.default.fileExists(atPath: micWav.path)
        // No app temp is the microphone-only shape, which is recoverable from
        // the mic track alone. With neither there is nothing to rescue.
        guard temp != nil || hasMic else {
            throw RecorderError.noAudioData
        }
        let interrupted = InProgressRecording.read(from: inProgressMarker(stem: stem, in: recDir))
        // The nearest thing to a stop time a crash leaves.
        let lastWrite = lastTrackWrite(stem: stem, in: recDir)
        if hasMic { _ = try? WavHeaderRepair.repairIfNeeded(at: micWav) }

        let rate = temp?.isLegacy == true ? defaultRecordRate : AudioConstants.targetSampleRate
        let channels = temp?.isLegacy == true ? defaultAppChannels : 1
        let result = AudioCaptureResult(
            appAudioFileURL: temp?.url,
            micAudioFileURL: hasMic ? micWav : nil,
            actualSampleRate: rate,
            actualChannels: channels,
            micDelay: interrupted?.micDelaySeconds ?? 0,
        )
        let startedAt = interrupted?.startedAt ?? .distantPast
        return try buildRecording(
            from: result,
            recordingsDir: recDir,
            timestamp: stem,
            recordingStartDate: startedAt,
            recordingStopDate: interrupted == nil ? startedAt : lastWrite ?? startedAt,
            format: CaptureFormat(
                requestedChannels: channels,
                requestedRate: rate,
                targetRate: AudioConstants.targetSampleRate,
            ),
        ) { built in
            var recording = built
            recording.micMuteIntervals = MicMuteLog.recoveredIntervals(stem: stem, in: recDir, micTrack: built.micPath)
            interrupted?.context?.writeSidecar(for: recording)
        }.mixPath
    }

    /// Scan `dir` for crashed recordings (see `crashedRecordingStems`) and
    /// re-mix each. Returns the count recovered. One that can't be re-mixed is
    /// left as it is, a damaged mix it may have included; `onFailure` gets its
    /// stem when there is audio in it. The next call tries it again unless
    /// `skipping` says not to. Runs from the
    /// launch queue-build (the first watch-start / enqueue), before
    /// `recoverOrphanedRecordings` enqueues the recovered `_mix.wav`.
    ///
    /// `minAge` skips a `.tmp` still being written by an in-progress recording
    /// (its mtime is recent; a crashed recording's temp predates the relaunch
    /// gap). The queue-build Task that calls this is fired by a watch-start
    /// immediately before the loop may begin a new recording, so the guard is
    /// load-bearing — not cosmetic.
    ///
    /// Not safe to run twice at once on one folder: two overlapping calls
    /// select the same stem before either has mixed it. Production calls it
    /// through `StagingRecoveryGate`.
    @discardableResult
    package nonisolated static func recoverCrashedRecordings(
        in dir: URL,
        minAge: TimeInterval = 30,
        now: Date = Date(),
        skipping: (String) -> Bool = { _ in false },
        onFailure: (String) -> Void = { _ in },
    ) -> Int {
        let fm = FileManager.default
        let names = ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).filter { name in
            guard name.hasSuffix(RecordingFileSuffix.mix) else { return true }
            return hasItsMix(stem: String(name.dropLast(RecordingFileSuffix.mix.count)), in: dir)
        }
        let cutoff = now.addingTimeInterval(-minAge)
        var recovered = 0
        for stem in crashedRecordingStems(in: names) where !skipping(stem) {
            // Freshness is read off the TRACKS, not the marker: the marker is
            // written early on and then not until the stop, so an hour into a
            // live recording it looks ancient while the tracks are still
            // growing. Re-mixing under a running writer is what this guard
            // exists to prevent.
            if lastTrackWrite(stem: stem, in: dir).map({ $0 > cutoff }) ?? true { continue }
            // Its stop waits for a disk that does not answer, so the files look old.
            if tracks(stem: stem, in: dir).contains(where: UnfinishedTrack.includes) { continue }
            do {
                let mix = try recoverCrashedRecording(stem: stem, in: dir)
                // The mix alone would already stop `crashedRecordingStems` from
                // re-reporting this stem; the marker goes too so a recovery
                // whose mix is later moved into the output folder cannot look
                // like a fresh crash.
                try? fm.removeItem(at: inProgressMarker(stem: stem, in: dir))
                logger.info("Recovered crashed recording: \(mix.lastPathComponent)")
                recovered += 1
            } catch {
                // The stem stays redacted: for re-imports it is title-derived.
                // `logText` names no file, unlike the error's description.
                logger.warning("Could not recover crashed recording \(stem): \(error.logText, privacy: .public)")
                if holdsAudio(stem: stem, in: dir) { onFailure(stem) }
            }
        }
        return recovered
    }

    /// Optional live-buffer sinks installed by an external live transcription
    /// controller. Set before calling `start(...)` — the next capture session
    /// hands a copy of every mic/app buffer to these sinks alongside the
    /// existing file write. Default nil = batch-only behaviour preserved.
    package var micLiveSink: LiveAudioSink?
    package var appLiveSink: LiveAudioSink?

    /// Whether the next capture session runs the opt-in silent-track watchdog
    /// (issue #672). Set before `start(...)`, like the sinks above, by the
    /// recorder factory from `AppSettings.silentTrackWatchdogEnabled`. A
    /// property rather than another `start` argument so the `RecordingProvider`
    /// doubles, which record nothing, do not all have to learn it.
    package var silentTrackWatchdogEnabled = false

    /// Whether the next recording silences its microphone from the first buffer.
    /// Set before `start(...)`, like the property above. A microphone-only
    /// recording ignores it: the microphone is the only thing it records.
    /// The watch loop sets it through `muteMicFromStart()` when it continues a
    /// muted call.
    package var micStartsMuted = false

    /// Whether the next capture session lifts the built-in mic's raw array
    /// state (issue #1090). Set before `start(...)` by the recorder factory
    /// from `AppSettings.boostQuietBuiltInMic`, like the properties above.
    package var boostQuietBuiltInMic = true

    /// Where the raw-array boost's earned gains are kept between recordings;
    /// set by the recorder factory. Used only with the boost on.
    package var micRawArrayGainStore: MicRawArrayGainStore?

    /// Called once by a stop that goes on although not all of the audio is in its
    /// file, before it waits for that. Set before `start(...)`.
    package var onTracksUnfinished: (() -> Void)?

    /// Writes the in-progress marker. A test looks at the thread it is called on.
    var writeMarker: @Sendable (InProgressRecording, URL) -> Void = { $0.write(to: $1) }

    package func muteMicFromStart() {
        micStartsMuted = true
    }

    package func noteContext(_ context: RecordingContext) {
        self.context = context
        saveMarker()
    }

    /// Write the marker of the running recording. Nothing between recordings:
    /// a marker that comes back after the stop reads as a crash.
    private func saveMarker() {
        guard let stem = startTimestamp else { return }
        writeMarker(
            InProgressRecording(startedAt: recordingStartDate, context: context, micDelaySeconds: micDelay),
            Self.inProgressMarker(stem: stem, in: recordingsDir),
        )
    }

    /// Save the offset between the tracks once both have begun. Polled, since
    /// it can take the app minutes to play its first sound and the buffers
    /// arrive on real-time threads.
    private func saveMicDelayOnceKnown() {
        guard let stem = startTimestamp else { return }
        Task { [weak self] in
            while self?.isWaitingForMicDelay(stem: stem) == true {
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    /// False once the offset of recording `stem` is saved or the recording over.
    private func isWaitingForMicDelay(stem: String) -> Bool {
        guard startTimestamp == stem, let session = captureSession else { return false }
        guard let measured = session.measuredMicDelay else { return true }
        micDelay = measured
        saveMarker()
        return false
    }

    package private(set) var canMuteMic = false
    package private(set) var isMicMuted = false

    /// Mutes this recording only. The call, and the OS microphone indicator, are
    /// unaffected. Saved at each toggle so a crash cannot lose the mute times.
    package func setMicMuted(_ muted: Bool) {
        guard let timeline = captureSession?.setMicMuted(muted), let stem = startTimestamp else { return }

        isMicMuted = timeline.isMuted
        MicMuteLog.write(timeline, stem: stem, in: recordingsDir)
    }

    /// Start recording whichever channels `source` asks for.
    package func start(
        source: RecordingSource,
        micDeviceUID: String? = nil,
        debugLogging: Bool = false,
    ) throws {
        guard !isRecording else { return }
        stopped = LastRecordingCapture()

        try FileManager.default.createDirectory(at: recordingsDir, withIntermediateDirectories: true)

        let ts = Self.timestamp()
        startTimestamp = ts

        // Written before capture opens and removed in `stop()`, so a surviving
        // one means this process died mid-recording. The app temp says the same
        // for a recording that taps an app; this covers the ones that do not.
        recordingStartDate = Date()
        saveMarker()

        // ── AudioTapLib capture session ──
        // A source with no target opens no tap at all, so it gets neither a
        // temp file nor a PID list; the session then has the mic as its only
        // channel and treats a mic failure as terminal.
        let appTempURL: URL? = source.capturesAppAudio
            ? recordingsDir.appendingPathComponent("\(ts)\(RecordingFileSuffix.appRaw)")
            : nil
        let micURL: URL? = source.capturesMicrophone
            ? recordingsDir.appendingPathComponent("\(ts)\(RecordingFileSuffix.mic)")
            : nil

        // Electron/WebView2 apps (Teams 2.x, Slack, Discord) render call
        // audio in helper/renderer children rather than the shell process
        // the OS sees as the window owner. Tap the whole bundle tree so we
        // catch whichever child holds the audio handle; fall back to the
        // root PID alone if the bundle URL is unavailable.
        let tapSelection = source.appPID.map(selectTapPIDs)

        let session: any AudioCapturing
        do {
            session = try makeCaptureSession(AudioCaptureConfiguration(
                pids: tapSelection?.kept ?? [],
                appOutputURL: appTempURL,
                micOutputURL: micURL,
                sampleRate: recordRate,
                channels: appChannels,
                droppedHelpers: tapSelection?.dropped ?? [],
                callAudioBundleIDs: tapSelection?.callAudioBundleIDs ?? [],
                micDeviceUID: (micDeviceUID?.isEmpty ?? true) ? nil : micDeviceUID,
                debugLogging: debugLogging,
                silentTrackWatchdog: silentTrackWatchdogEnabled,
                appLiveSink: appLiveSink,
                micLiveSink: micLiveSink,
                micStartsMuted: micStartsMuted && source.capturesAppAudio,
                boostQuietBuiltInMic: boostQuietBuiltInMic,
                micRawArrayStartGains: rawArrayStartGains,
            ))
            try session.start()
        } catch {
            // Nothing else would ever remove it: `stop()` is unreachable with
            // `isRecording` still false, and the cleanup pass below keys on
            // tracks this start never created. The marker means "interrupted
            // mid-recording", and a start that never opened is not that.
            try? FileManager.default.removeItem(at: Self.inProgressMarker(stem: ts, in: recordingsDir))
            startTimestamp = nil
            throw error
        }
        captureSession = session
        canMuteMic = session.hasOpenMic
        isMicMuted = false
        if micStartsMuted, source.capturesAppAudio { setMicMuted(true) }

        isRecording = true
        recordingStartDate = Date()
        saveMarker()
        if source.capturesAppAudio, source.capturesMicrophone { saveMicDelayOnceKnown() }

        logger.info("Recording started: \(source.logDescription), \(self.recordRate) Hz, \(self.appChannels)ch")
    }

    /// Stop recording and produce a mixed WAV: `stopCapture` is the only
    /// hardware-bound part, `finish` the testable file work. Throws when the disk
    /// has not taken a track yet, since only `stopOffMain` waits for that; the
    /// tracks stay for the recovery.
    package func stop() throws -> RecordingResult {
        let stopped = try stopCapture()
        stopped.saveMarker()
        guard stopped.captureResult.unfinishedTracks.isEmpty else { throw RecorderError.tracksUnfinished }
        return try Self.finish(stopped)
    }

    /// `stop()` with `finish` on a detached task: file work that takes
    /// seconds at the end of a long recording (17 s an hour, debug build).
    /// `stopCapture` stays on the main actor: the capture objects serialize
    /// their device and restart callbacks on the main queue, and their stop
    /// mutates the same state. A track the disk has not taken yet is
    /// waited for in between, for as long as that takes: the mix is made from
    /// the files, and the raw temp goes with it.
    package func stopOffMain() async throws -> RecordingResult {
        let stopped = try stopCapture()
        // Asked here and not when the capture stopped waiting: a track can have
        // been finished while the other one was stopped.
        if !stopped.captureResult.unfinishedTracks.allSatisfy(\.isFinished) { onTracksUnfinished?() }
        // Until the offset is on the disk too. The tracks can be finished before
        // that, and a quit would end the process, or a recovery mix without it.
        let recording = UnfinishedTrack(files: Self.tracks(stem: stopped.timestamp, in: stopped.recordingsDir))
        return try await Task.detached(priority: .userInitiated) {
            // Before the wait, which a forced quit can cut short.
            stopped.saveMarker()
            let written = await stopped.whenWritten()
            recording.finish()
            return try Self.finish(written)
        }.value
    }

    /// End the capture session and take what the file work needs.
    private func stopCapture() throws -> StoppedCapture {
        guard isRecording else {
            throw RecorderError.notRecording
        }

        isRecording = false
        canMuteMic = false
        isMicMuted = false

        guard let session = captureSession else {
            throw RecorderError.noAudioData
        }
        // Before the teardown: closing the devices is not recorded time.
        let stopDate = Date()
        let captureResult = session.stop()
        rememberRawArrayGain(captureResult.micRawArraySettledGain)
        // After the stop, which seals both: no give-up or event follows.
        stopped = LastRecordingCapture(micGaveUp: session.micCaptureGaveUp, events: session.captureEvents)
        captureSession = nil

        let ts = startTimestamp ?? Self.timestamp()
        let about = context
        startTimestamp = nil
        context = nil
        micDelay = nil

        // The capture session writes 16 kHz mono (in-IOProc resample), so that —
        // not the device-facing recordRate/appChannels — is the expected file
        // format; a buildRecording mismatch warning then means the resampler
        // fallback wrote raw native-rate audio.
        return StoppedCapture(
            captureResult: captureResult,
            recordingsDir: recordingsDir,
            timestamp: ts,
            recordingStartDate: recordingStartDate,
            recordingStopDate: stopDate,
            context: about,
            format: CaptureFormat(requestedChannels: 1, requestedRate: targetRate, targetRate: targetRate),
            writeMarker: writeMarker,
        )
    }

    // Pinned Gregorian/POSIX: these stems are the final user-visible filenames
    // in record-only mode, so the year must not localize into a regional calendar.
    private static let timestampFormatter = DateFormatter.filenameStamp("yyyyMMdd_HHmmss")

    private static func timestamp() -> String {
        timestampFormatter.string(from: Date())
    }
}
