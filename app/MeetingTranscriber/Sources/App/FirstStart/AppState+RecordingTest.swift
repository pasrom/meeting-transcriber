import Audio
import Pipeline

extension AppState {
    /// The test recording of the welcome window. A recording and captions open the
    /// same devices, so it does not start while one runs, and one that starts ends
    /// it first.
    func makeRecordingTest(
        ensureMicAccess: @escaping @MainActor () async -> Bool = Permissions.ensureMicrophoneAccess,
        playSound: @escaping @MainActor () async throws -> PlayingTestSound = { try await TestSoundPlayer.play() },
        makeSession: @escaping CaptureSessionFactory = { LiveCaptureSession.make($0) },
    ) -> RecordingTest {
        let isBusy: @MainActor () -> Bool = { [weak self] in
            guard let self else { return true }
            return watching.isManualRecording || capturesForCaptions
        }
        // Whoever is told that the app side works must not be refused an app on its own next.
        let onAppAudioHeard: @MainActor () -> Void = { [permissions] in permissions.noteAppAudioHeard() }
        let hooks = RecordingTest.Hooks(
            makeSession: makeSession,
            ensureMicAccess: { [permissions] in
                let isGranted = await ensureMicAccess()
                // The window says so itself, so whether it is news does not matter.
                _ = permissions.noteMicrophoneAnswer(granted: isGranted)
                return isGranted
            },
            playSound: playSound,
            isBusy: isBusy,
            onAppAudioHeard: onAppAudioHeard,
        )
        let test = RecordingTest(settings: settings, hooks: hooks)
        watching.willOpenDevices = { [weak test] in test?.giveWay() }
        standaloneCaptions.willOpenDevices = { [weak test] in test?.giveWay() }
        return test
    }
}
