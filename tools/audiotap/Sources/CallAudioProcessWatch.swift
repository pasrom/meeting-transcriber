import CoreAudio
import Foundation
import os

private let logger = Logger(subsystem: "com.meetingtranscriber.audiotap", category: "AppAudioCapture")

/// Follows the processes that carry a recorded app's call audio while the
/// recording runs, so one that connects to Core Audio after the tap was built
/// is noticed (issue #1148). It only looks and reports; what follows from a
/// report is `AppAudioCapture+CallAudio`.
///
/// Core Audio says when its process list changes, so nothing polls. Every
/// read runs on a queue of its own that nothing waits on, like the
/// silent-track diagnostics': one that never returns out of coreaudiod (issue
/// #588) costs that thread and the following of this recording, not the
/// main queue. Changes that arrive during a read are answered by one more.
final class CallAudioProcessWatch: @unchecked Sendable {
    /// Calls the block at every change of the process list, on any thread,
    /// and returns what ends that, nil when Core Audio refused. Injected in tests.
    typealias Subscribe = @Sendable (@escaping @Sendable () -> Void) -> (@Sendable () -> Void)?

    let lookup: CallAudioProcessLookup

    private struct State {
        /// Told the live processes, on the main queue. Nil before `start` and
        /// after `stop`.
        var onRead: (@Sendable ([TappedProcess]) -> Void)?
        var readQueued = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let queue = DispatchQueue(label: "com.meetingtranscriber.audiotap.call-audio", qos: .userInitiated)
    private let subscribe: Subscribe
    /// Touched only on `queue`.
    private var unsubscribe: (@Sendable () -> Void)?

    init(lookup: CallAudioProcessLookup, subscribe: @escaping Subscribe = CallAudioProcessWatch.processListChanges) {
        self.lookup = lookup
        self.subscribe = subscribe
    }

    /// Follow from now on. Does nothing for an app without an entry, which
    /// is nearly every recording.
    func start(_ onRead: @escaping @Sendable ([TappedProcess]) -> Void) {
        guard !lookup.bundleIDs.isEmpty else { return }
        state.withLock { $0.onRead = onRead }
        queue.async { [self] in
            unsubscribe = subscribe { [weak self] in self?.check() }
            if unsubscribe == nil {
                logger.error("App audio: Core Audio refused the process list listener; a call audio process that appears later is not followed")
            }
        }
        // After the subscription, so a process that appears in between is
        // seen by one or the other.
        check()
    }

    /// Read the live processes and report them. Safe from any thread.
    func check() {
        let queues = state.withLock { state -> Bool in
            guard state.onRead != nil, !state.readQueued else { return false }
            state.readQueued = true
            return true
        }
        guard queues else { return }
        queue.async { [self] in
            // Before the read, so a change during it queues another.
            state.withLock { $0.readQueued = false }
            let live = lookup.live()
            DispatchQueue.main.async { [self] in
                state.withLock { $0.onRead }?(live)
            }
        }
    }

    func stop() {
        state.withLock { $0.onRead = nil }
        queue.async { [self] in
            unsubscribe?()
            unsubscribe = nil
        }
    }

    /// The C listener and not the block one: from Swift, removing a block
    /// listener returns `noErr` and it keeps firing, even with the same stored
    /// block passed to both calls (measured on macOS 27.3).
    static let processListChanges: Subscribe = { onChange in
        // Never released: a call can still be under way when the removal
        // returns. One small object per recording of an app with an entry.
        let context = Unmanaged.passRetained(ChangeHandler(onChange)).toOpaque()
        let listener: AudioObjectPropertyListenerProc = { _, _, _, context in
            if let context {
                Unmanaged<ChangeHandler>.fromOpaque(context).takeUnretainedValue().run()
            }
            return noErr
        }
        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = AudioProcessObject.listAddress
        guard AudioObjectAddPropertyListener(system, &address, listener, context) == noErr else { return nil }
        let registered = UInt(bitPattern: context)
        return {
            var address = AudioProcessObject.listAddress
            AudioObjectRemovePropertyListener(system, &address, listener, UnsafeMutableRawPointer(bitPattern: registered))
        }
    }

    private final class ChangeHandler: Sendable {
        let run: @Sendable () -> Void

        init(_ run: @escaping @Sendable () -> Void) {
            self.run = run
        }
    }
}
