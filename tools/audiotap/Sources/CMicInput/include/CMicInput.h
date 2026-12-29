// The realtime half of both captures, the microphone's (MicInputSession) and
// the app tap's (AppTapIntake): the device IO proc, the ring it copies into, and
// the gate that decides whether it may.
//
// C rather than Swift because the IO proc runs on the HAL's realtime thread,
// where nothing may allocate, lock or enter the Swift runtime, and because
// Swift's own atomics need macOS 15 while this package supports 14.
#ifndef C_MIC_INPUT_H
#define C_MIC_INPUT_H

#include <CoreAudio/CoreAudio.h>
#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// One producer, the IO proc, and one consumer at a time: the microphone's worker
// thread, or whatever runs on the app track's write queue.

/// Captured audio on its way from the IO proc to the worker: float samples and
/// one stamp per callback.
typedef struct MicInputRing MicInputRing;

/// What one callback delivered.
typedef struct {
    /// Host time of the first frame: the device's own stamp, or the time of
    /// arrival for a callback that came without one.
    uint64_t hostTime;
    /// The device's sample clock at the first frame; a finite number if valid.
    double sampleTime;
    uint32_t frames;
    /// Samples per frame.
    uint32_t channels;
    /// The streams the callback brought, recorded or not.
    uint32_t streams;
    bool sampleTimeValid;
    /// Host time at which the callback began.
    uint64_t arrivalTime;
    /// The longest any callback took since the last slice, in host ticks. Not
    /// this one: it is still running when the slice is handed over.
    uint64_t longestCallback;
    /// Frames of the callbacks between the last slice and this one, which were
    /// dropped because the ring was full.
    uint64_t lostFrames;
} MicInputSlice;

/// For a device whose streams have `channels` channels in all, every one of
/// them recorded. Null when out of memory or when a count is zero.
MicInputRing *_Nullable MicInputRingCreate(uint32_t channels, uint32_t capacityFrames);
/// For the aggregate device around a process tap: only the last stream is
/// recorded, the tap's own (issue #803), with as many channels as it brings.
/// A callback whose tap stream has no data is a slice of 0 frames, since it
/// says that the device runs. Null when out of memory or for no capacity.
MicInputRing *_Nullable MicInputRingCreateForTap(uint32_t capacitySamples);
/// Which of a callback's streams that is, or -1 for a callback without any.
int32_t MicInputTapStreamIndex(uint32_t streamCount);
/// Only once no callback can be inside (`MicInputGateClose` returned true) and
/// the consumer is done with it.
void MicInputRingDestroy(MicInputRing *ring);

/// Consumer: the oldest slice not consumed yet; false when there is none.
bool MicInputRingPeek(MicInputRing *ring, MicInputSlice *slice);
/// Consumer: one channel of the slice last peeked, `slice.frames` samples.
void MicInputRingCopyChannel(MicInputRing *ring, uint32_t channel, float *destination);
/// Consumer: all of the slice last peeked, `slice.frames * slice.channels`
/// interleaved samples.
void MicInputRingCopyInterleaved(MicInputRing *ring, float *destination);
/// Consumer: give the slice last peeked back to the producer.
void MicInputRingConsume(MicInputRing *ring);
/// Consumer: sleep until a slice arrives, a wake, or the timeout. May return
/// early with nothing there. False on the timeout.
bool MicInputRingWait(MicInputRing *ring, uint32_t timeoutMilliseconds);
/// Wake a waiting consumer without a slice. Any thread.
void MicInputRingWake(MicInputRing *ring);

/// Frames dropped because the consumer was too far behind.
uint64_t MicInputRingDroppedFrames(const MicInputRing *ring);
/// Callbacks dropped because their buffers were not laid out as the ring was
/// made for.
uint64_t MicInputRingRejectedCallbacks(const MicInputRing *ring);

/// The IO proc's client data, and the only memory a callback may touch without
/// proof that it still exists. Never freed: the HAL promises nothing about a
/// callback in flight when `AudioDeviceStop` or `AudioDeviceDestroyIOProcID`
/// returns, so about twenty bytes per session are left behind instead of
/// guessing when the last one is over.
typedef struct MicInputGate MicInputGate;

/// An open gate in front of `ring`; null when out of memory.
MicInputGate *_Nullable MicInputGateCreate(MicInputRing *ring);

/// Shut the gate and wait until no callback is behind it. True once that is
/// certain: no callback, however late, touches the ring from then on. False if
/// one was still inside after the timeout; the ring must then never be freed.
/// Makes no HAL call, so a stuck HAL cannot hold it up.
bool MicInputGateClose(MicInputGate *gate, uint64_t timeoutNanoseconds);

/// The two ends of a callback: the ring if the gate is open, which keeps it
/// alive until `MicInputGateLeave`, else null, with nothing to leave. For the
/// IO proc, and for a test that holds a callback inside.
MicInputRing *_Nullable MicInputGateEnter(MicInputGate *gate);
void MicInputGateLeave(MicInputGate *gate);

/// The `AudioDeviceIOProc`; its client data is a `MicInputGate`.
OSStatus MicInputGateIOProc(
    AudioObjectID device, const AudioTimeStamp *now,
    const AudioBufferList *input, const AudioTimeStamp *inputTime,
    AudioBufferList *output, const AudioTimeStamp *outputTime,
    void *_Nullable gate);

/// Tell the HAL that `procID` leaves all of `device`'s output streams alone,
/// so recording from a device that also plays does not start its output side.
OSStatus MicInputDisableOutputStreams(AudioObjectID device, AudioDeviceIOProcID procID, uint32_t streamCount);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif

#endif
