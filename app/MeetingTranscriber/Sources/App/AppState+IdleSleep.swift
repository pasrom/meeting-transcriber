import Pipeline

extension AppState {
    /// Whether something is under way that the Mac going to sleep would stop
    /// half-way (see `IdleSleepGuard`).
    ///
    /// A recording counts although Core Audio keeps the Mac awake by itself while
    /// audio runs (`kAudioHardwarePropertySleepingIsAllowed`, 0 unless a process
    /// sets it): none runs while a device change or a retry restarts the capture,
    /// nor while a stopped recording is mixed, before its job exists.
    ///
    /// Only a recording has no limit: a long one changes nothing here until it
    /// ends, while a job that stops changing is stuck. The mix after a call counts
    /// as recording too, unless watching was stopped during the call.
    var macAwakeNeed: IdleSleepNeed {
        if watching.isRecording { return .always }
        return watching.mayStillEnqueueStoppedRecording || pipeline.queue.isWorkingOnAJob ? .whileProgressing : .sleepAllowed
    }
}
