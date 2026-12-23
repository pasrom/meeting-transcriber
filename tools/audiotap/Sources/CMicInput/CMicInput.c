#include "CMicInput.h"

#include <mach/mach.h>
#include <mach/mach_time.h>
#include <mach/semaphore.h>
#include <math.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

/// Callbacks the ring can hold; bounds a device with a very small buffer.
enum { kSliceCapacity = 2048 };

struct MicInputRing {
    uint32_t channels;
    uint32_t capacity;
    /// Interleaved, `capacity` frames.
    float *samples;
    MicInputSlice slices[kSliceCapacity];
    // Counts that only grow. The producer owns the first of each pair and the
    // consumer the second; each reads the other's with acquire and publishes
    // its own with release, so what lies between the two belongs to one side.
    _Atomic uint64_t framesWritten;
    _Atomic uint64_t framesRead;
    _Atomic uint64_t slicesWritten;
    _Atomic uint64_t slicesRead;
    _Atomic uint64_t droppedFrames;
    _Atomic uint64_t rejectedCallbacks;
    semaphore_t arrived;
};

struct MicInputGate {
    _Atomic(MicInputRing *) ring;
    _Atomic uint32_t inside;
};

// MARK: - Ring

MicInputRing *MicInputRingCreate(uint32_t channels, uint32_t capacityFrames) {
    if (channels == 0 || capacityFrames == 0) return NULL;
    MicInputRing *ring = calloc(1, sizeof *ring);
    if (!ring) return NULL;
    ring->channels = channels;
    ring->capacity = capacityFrames;
    ring->samples = calloc((size_t)capacityFrames * channels, sizeof(float));
    if (!ring->samples) {
        free(ring);
        return NULL;
    }
    // Back the memory now: the first write to a fresh page is a fault, and the
    // IO proc would take it on the realtime thread.
    for (size_t index = 0; index < (size_t)capacityFrames * channels; index += 1024) {
        ((volatile float *)ring->samples)[index] = 0;
    }
    for (size_t index = 0; index < kSliceCapacity; index += 64) {
        ((volatile MicInputSlice *)ring->slices)[index].frames = 0;
    }
    if (semaphore_create(mach_task_self(), &ring->arrived, SYNC_POLICY_FIFO, 0) != KERN_SUCCESS) {
        free(ring->samples);
        free(ring);
        return NULL;
    }
    return ring;
}

void MicInputRingDestroy(MicInputRing *ring) {
    semaphore_destroy(mach_task_self(), ring->arrived);
    free(ring->samples);
    free(ring);
}

bool MicInputRingPeek(MicInputRing *ring, MicInputSlice *slice) {
    uint64_t next = atomic_load_explicit(&ring->slicesRead, memory_order_relaxed);
    if (next == atomic_load_explicit(&ring->slicesWritten, memory_order_acquire)) return false;
    *slice = ring->slices[next % kSliceCapacity];
    return true;
}

void MicInputRingCopyChannel(MicInputRing *ring, uint32_t channel, float *destination) {
    uint64_t start = atomic_load_explicit(&ring->framesRead, memory_order_relaxed);
    uint32_t frames = ring->slices[atomic_load_explicit(&ring->slicesRead, memory_order_relaxed) % kSliceCapacity].frames;
    for (uint32_t frame = 0; frame < frames; frame++) {
        destination[frame] = ring->samples[((start + frame) % ring->capacity) * ring->channels + channel];
    }
}

void MicInputRingConsume(MicInputRing *ring) {
    uint64_t slice = atomic_load_explicit(&ring->slicesRead, memory_order_relaxed);
    uint32_t frames = ring->slices[slice % kSliceCapacity].frames;
    atomic_fetch_add_explicit(&ring->framesRead, frames, memory_order_release);
    atomic_store_explicit(&ring->slicesRead, slice + 1, memory_order_release);
}

bool MicInputRingWait(MicInputRing *ring, uint32_t timeoutMilliseconds) {
    mach_timespec_t timeout = {
        .tv_sec = timeoutMilliseconds / 1000,
        .tv_nsec = (clock_res_t)(timeoutMilliseconds % 1000) * 1000000,
    };
    return semaphore_timedwait(ring->arrived, timeout) != KERN_OPERATION_TIMED_OUT;
}

void MicInputRingWake(MicInputRing *ring) {
    semaphore_signal(ring->arrived);
}

uint64_t MicInputRingDroppedFrames(const MicInputRing *ring) {
    return atomic_load_explicit(&ring->droppedFrames, memory_order_relaxed);
}

uint64_t MicInputRingRejectedCallbacks(const MicInputRing *ring) {
    return atomic_load_explicit(&ring->rejectedCallbacks, memory_order_relaxed);
}

/// The frames of one callback, 0 when there are none, and whether its buffers
/// are laid out as the ring expects: every stream the same length, and as many
/// channels in all as the ring has. A stream without data counts as silent.
static bool layoutMatches(const MicInputRing *ring, const AudioBufferList *input, uint32_t *framesOut) {
    uint32_t channels = 0;
    uint32_t frames = 0;
    bool haveLength = false;
    for (uint32_t index = 0; index < input->mNumberBuffers; index++) {
        const AudioBuffer *buffer = &input->mBuffers[index];
        uint32_t width = buffer->mNumberChannels;
        if (width > ring->channels - channels) return false;
        channels += width;
        if (!buffer->mData || width == 0) continue;
        uint32_t length = buffer->mDataByteSize / (uint32_t)sizeof(float) / width;
        if (haveLength && length != frames) return false;
        haveLength = true;
        frames = length;
    }
    *framesOut = frames;
    return channels == ring->channels;
}

/// Producer. `inputTime` belongs to the first frame.
static void ringWrite(MicInputRing *ring, const AudioBufferList *input, const AudioTimeStamp *inputTime) {
    if (!input || !inputTime) return;
    uint32_t frames = 0;
    if (!layoutMatches(ring, input, &frames)) {
        atomic_fetch_add_explicit(&ring->rejectedCallbacks, 1, memory_order_relaxed);
        return;
    }
    if (frames == 0) return;

    uint64_t start = atomic_load_explicit(&ring->framesWritten, memory_order_relaxed);
    uint64_t slice = atomic_load_explicit(&ring->slicesWritten, memory_order_relaxed);
    if (start + frames - atomic_load_explicit(&ring->framesRead, memory_order_acquire) > ring->capacity ||
        slice - atomic_load_explicit(&ring->slicesRead, memory_order_acquire) >= kSliceCapacity) {
        atomic_fetch_add_explicit(&ring->droppedFrames, frames, memory_order_relaxed);
        return;
    }

    uint32_t base = 0;
    for (uint32_t index = 0; index < input->mNumberBuffers; index++) {
        const float *source = input->mBuffers[index].mData;
        uint32_t width = input->mBuffers[index].mNumberChannels;
        for (uint32_t frame = 0; frame < frames; frame++) {
            float *target = ring->samples + ((start + frame) % ring->capacity) * ring->channels + base;
            for (uint32_t channel = 0; channel < width; channel++) {
                target[channel] = source ? source[frame * width + channel] : 0;
            }
        }
        base += width;
    }
    bool stamped = (inputTime->mFlags & kAudioTimeStampHostTimeValid) != 0;
    ring->slices[slice % kSliceCapacity] = (MicInputSlice){
        .hostTime = stamped ? inputTime->mHostTime : mach_absolute_time(),
        .sampleTime = inputTime->mSampleTime,
        .frames = frames,
        .sampleTimeValid = (inputTime->mFlags & kAudioTimeStampSampleTimeValid) != 0
            && isfinite(inputTime->mSampleTime),
    };
    atomic_store_explicit(&ring->framesWritten, start + frames, memory_order_relaxed);
    atomic_store_explicit(&ring->slicesWritten, slice + 1, memory_order_release);
    semaphore_signal(ring->arrived);
}

// MARK: - Gate
//
// Why a closed gate is certain. A callback counts itself in and then loads the
// ring; a close takes the ring away and then reads the count. All four are
// sequentially consistent, so they have one order. If the callback's load came
// before the close's exchange, its count-up came before too, and the close
// sees it and waits for the count-down, which comes after the callback's last
// touch of the ring. If it came after, the callback loads null and touches
// nothing. No property of the HAL is part of the argument.

MicInputGate *MicInputGateCreate(MicInputRing *ring) {
    MicInputGate *gate = calloc(1, sizeof *gate);
    if (gate) atomic_store(&gate->ring, ring);
    return gate;
}

MicInputRing *MicInputGateEnter(MicInputGate *gate) {
    atomic_fetch_add(&gate->inside, 1);
    MicInputRing *ring = atomic_load(&gate->ring);
    if (!ring) atomic_fetch_sub(&gate->inside, 1);
    return ring;
}

void MicInputGateLeave(MicInputGate *gate) {
    atomic_fetch_sub(&gate->inside, 1);
}

bool MicInputGateClose(MicInputGate *gate, uint64_t timeoutNanoseconds) {
    atomic_exchange(&gate->ring, NULL);
    uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    while (atomic_load(&gate->inside) != 0) {
        if (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start > timeoutNanoseconds) return false;
        nanosleep(&(struct timespec){.tv_nsec = 50000}, NULL);
    }
    return true;
}

OSStatus MicInputGateIOProc(
    AudioObjectID device, const AudioTimeStamp *now,
    const AudioBufferList *input, const AudioTimeStamp *inputTime,
    AudioBufferList *output, const AudioTimeStamp *outputTime,
    void *clientData) {
    MicInputGate *gate = clientData;
    MicInputRing *ring = MicInputGateEnter(gate);
    if (!ring) return noErr;
    ringWrite(ring, input, inputTime);
    MicInputGateLeave(gate);
    return noErr;
}

OSStatus MicInputDisableOutputStreams(AudioObjectID device, AudioDeviceIOProcID procID, uint32_t streamCount) {
    // The struct ends in a one-element array standing in for `streamCount`
    // entries; calloc leaves each at 0, the value for "not used".
    size_t size = offsetof(AudioHardwareIOProcStreamUsage, mStreamIsOn) + streamCount * sizeof(UInt32);
    AudioHardwareIOProcStreamUsage *usage = calloc(1, size > sizeof *usage ? size : sizeof *usage);
    if (!usage) return kAudioHardwareUnspecifiedError;
    usage->mIOProc = (void *)procID;
    usage->mNumberStreams = streamCount;
    AudioObjectPropertyAddress address = {
        kAudioDevicePropertyIOProcStreamUsage, kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMain,
    };
    OSStatus status = AudioObjectSetPropertyData(device, &address, 0, NULL, (UInt32)size, usage);
    free(usage);
    return status;
}
