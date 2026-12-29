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
    /// What a callback has to bring, or 0 for the last stream as it comes.
    uint32_t channels;
    /// In samples, as are the two counts below that belong to it.
    uint64_t capacity;
    /// Interleaved.
    float *samples;
    /// The producer's own: see `MicInputSlice.longestCallback`.
    uint64_t longestCallback;
    /// The producer's own: see `MicInputSlice.lostFrames`.
    uint64_t lostFrames;
    MicInputSlice slices[kSliceCapacity];
    // Counts that only grow. The producer owns the first of each pair and the
    // consumer the second; each reads the other's with acquire and publishes
    // its own with release, so what lies between the two belongs to one side.
    _Atomic uint64_t samplesWritten;
    _Atomic uint64_t samplesRead;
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

static MicInputRing *createRing(uint32_t channels, uint64_t capacity) {
    if (capacity == 0) return NULL;
    MicInputRing *ring = calloc(1, sizeof *ring);
    if (!ring) return NULL;
    ring->channels = channels;
    ring->capacity = capacity;
    ring->samples = calloc((size_t)capacity, sizeof(float));
    if (!ring->samples) {
        free(ring);
        return NULL;
    }
    // Back the memory now: the first write to a fresh page is a fault, and the
    // IO proc would take it on the realtime thread.
    for (size_t index = 0; index < (size_t)capacity; index += 1024) {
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

MicInputRing *MicInputRingCreate(uint32_t channels, uint32_t capacityFrames) {
    return channels == 0 ? NULL : createRing(channels, (uint64_t)capacityFrames * channels);
}

MicInputRing *MicInputRingCreateForTap(uint32_t capacitySamples) {
    return createRing(0, capacitySamples);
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

static const MicInputSlice *peeked(const MicInputRing *ring) {
    return &ring->slices[atomic_load_explicit(&ring->slicesRead, memory_order_relaxed) % kSliceCapacity];
}

static uint64_t sampleCount(const MicInputSlice *slice) {
    return (uint64_t)slice->frames * slice->channels;
}

void MicInputRingCopyChannel(MicInputRing *ring, uint32_t channel, float *destination) {
    uint64_t start = atomic_load_explicit(&ring->samplesRead, memory_order_relaxed);
    const MicInputSlice *slice = peeked(ring);
    for (uint32_t frame = 0; frame < slice->frames; frame++) {
        destination[frame] = ring->samples[(start + (uint64_t)frame * slice->channels + channel) % ring->capacity];
    }
}

void MicInputRingCopyInterleaved(MicInputRing *ring, float *destination) {
    uint64_t start = atomic_load_explicit(&ring->samplesRead, memory_order_relaxed) % ring->capacity;
    uint64_t count = sampleCount(peeked(ring));
    uint64_t first = count < ring->capacity - start ? count : ring->capacity - start;
    memcpy(destination, ring->samples + start, first * sizeof(float));
    memcpy(destination + first, ring->samples, (count - first) * sizeof(float));
}

void MicInputRingConsume(MicInputRing *ring) {
    uint64_t slice = atomic_load_explicit(&ring->slicesRead, memory_order_relaxed);
    atomic_fetch_add_explicit(&ring->samplesRead, sampleCount(peeked(ring)), memory_order_release);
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

/// Whether a slice of this size fits; one that does not is counted as dropped.
static bool hasRoom(MicInputRing *ring, uint32_t frames, uint32_t channels) {
    uint64_t end = atomic_load_explicit(&ring->samplesWritten, memory_order_relaxed) + (uint64_t)frames * channels;
    uint64_t slice = atomic_load_explicit(&ring->slicesWritten, memory_order_relaxed);
    if (end - atomic_load_explicit(&ring->samplesRead, memory_order_acquire) <= ring->capacity &&
        slice - atomic_load_explicit(&ring->slicesRead, memory_order_acquire) < kSliceCapacity) return true;
    atomic_fetch_add_explicit(&ring->droppedFrames, frames, memory_order_relaxed);
    ring->lostFrames += frames;
    return false;
}

/// Hand a slice over whose samples are in place.
static void publish(
    MicInputRing *ring, uint32_t frames, uint32_t channels, uint32_t streams, const AudioTimeStamp *inputTime,
    uint64_t arrival) {
    uint64_t slice = atomic_load_explicit(&ring->slicesWritten, memory_order_relaxed);
    bool stamped = (inputTime->mFlags & kAudioTimeStampHostTimeValid) != 0;
    ring->slices[slice % kSliceCapacity] = (MicInputSlice){
        .hostTime = stamped ? inputTime->mHostTime : arrival,
        .sampleTime = inputTime->mSampleTime,
        .frames = frames,
        .channels = channels,
        .streams = streams,
        .sampleTimeValid = (inputTime->mFlags & kAudioTimeStampSampleTimeValid) != 0
            && isfinite(inputTime->mSampleTime),
        .arrivalTime = arrival,
        .longestCallback = ring->longestCallback,
        .lostFrames = ring->lostFrames,
    };
    ring->lostFrames = 0;
    ring->longestCallback = 0;
    atomic_fetch_add_explicit(&ring->samplesWritten, (uint64_t)frames * channels, memory_order_relaxed);
    atomic_store_explicit(&ring->slicesWritten, slice + 1, memory_order_release);
    semaphore_signal(ring->arrived);
}

int32_t MicInputTapStreamIndex(uint32_t streamCount) {
    return (int32_t)streamCount - 1;
}

/// Producer, for the tap: the last stream as it is.
static void ringWriteTap(MicInputRing *ring, const AudioBufferList *input, const AudioTimeStamp *inputTime, uint64_t arrival) {
    int32_t index = MicInputTapStreamIndex(input->mNumberBuffers);
    if (index < 0) return;
    const AudioBuffer *buffer = &input->mBuffers[index];
    uint32_t channels = buffer->mNumberChannels ? buffer->mNumberChannels : 1;
    uint32_t frames = buffer->mData ? buffer->mDataByteSize / (uint32_t)sizeof(float) / channels : 0;
    if (!hasRoom(ring, frames, channels)) return;

    uint64_t start = atomic_load_explicit(&ring->samplesWritten, memory_order_relaxed) % ring->capacity;
    uint64_t count = (uint64_t)frames * channels;
    uint64_t first = count < ring->capacity - start ? count : ring->capacity - start;
    if (count > 0) {
        const float *source = buffer->mData;
        memcpy(ring->samples + start, source, first * sizeof(float));
        memcpy(ring->samples, source + first, (count - first) * sizeof(float));
    }
    publish(ring, frames, channels, input->mNumberBuffers, inputTime, arrival);
}

/// Producer, for the microphone. `inputTime` belongs to the first frame.
static void ringWrite(MicInputRing *ring, const AudioBufferList *input, const AudioTimeStamp *inputTime, uint64_t arrival) {
    uint32_t frames = 0;
    if (!layoutMatches(ring, input, &frames)) {
        atomic_fetch_add_explicit(&ring->rejectedCallbacks, 1, memory_order_relaxed);
        return;
    }
    if (frames == 0 || !hasRoom(ring, frames, ring->channels)) return;

    uint64_t start = atomic_load_explicit(&ring->samplesWritten, memory_order_relaxed);
    uint32_t base = 0;
    for (uint32_t index = 0; index < input->mNumberBuffers; index++) {
        const float *source = input->mBuffers[index].mData;
        uint32_t width = input->mBuffers[index].mNumberChannels;
        for (uint32_t frame = 0; frame < frames; frame++) {
            // The capacity is a multiple of the channels, so a frame never wraps.
            float *target = ring->samples + (start + (uint64_t)frame * ring->channels) % ring->capacity + base;
            for (uint32_t channel = 0; channel < width; channel++) {
                target[channel] = source ? source[frame * width + channel] : 0;
            }
        }
        base += width;
    }
    publish(ring, frames, ring->channels, input->mNumberBuffers, inputTime, arrival);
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
    uint64_t arrival = mach_absolute_time();
    MicInputGate *gate = clientData;
    MicInputRing *ring = MicInputGateEnter(gate);
    if (!ring) return noErr;
    if (input && inputTime) {
        if (ring->channels == 0) ringWriteTap(ring, input, inputTime, arrival);
        else ringWrite(ring, input, inputTime, arrival);
        uint64_t took = mach_absolute_time() - arrival;
        if (took > ring->longestCallback) ring->longestCallback = took;
    }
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
