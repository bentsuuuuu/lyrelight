#ifndef LYRELIGHT_S1_RT_IOPROC_H
#define LYRELIGHT_S1_RT_IOPROC_H

#include <CoreAudio/CoreAudio.h>
#include <stdint.h>
#include "lyrelight_s1_dsp.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef struct LyreRtContext LyreRtContext;

typedef struct LyreRtSnapshot {
    uint64_t callback_count;
    uint64_t frames_captured;
    uint64_t frames_dropped;
    uint64_t last_callback_host_ns;
    uint64_t max_callback_duration_ns;
    uint64_t avg_callback_duration_ns;
    uint64_t non_zero_callbacks;
    float peak_abs;
} LyreRtSnapshot;

/* Monotonic system-wide Mach host clock in nanoseconds (shared across processes). */
uint64_t lyre_mach_now_ns(void);
uint64_t lyre_host_time_to_ns(uint64_t host_time);

/* Allocate/free RT context (called off the audio thread).
 * `tap_buffer_offset` skips any preceding input buffers belonging to a duplex clock subdevice. */
LyreRtContext * _Nullable lyre_rt_ctx_new(
    LyreRingBuffer * _Nonnull rb,
    uint32_t channels,
    uint32_t is_non_interleaved,
    uint32_t tap_buffer_offset
);
void lyre_rt_ctx_set_active(LyreRtContext * _Nullable ctx, uint32_t active);
void lyre_rt_ctx_reset_stats(LyreRtContext * _Nullable ctx);
void lyre_rt_ctx_snapshot(const LyreRtContext * _Nullable ctx, LyreRtSnapshot * _Nonnull out);
void lyre_rt_ctx_free(LyreRtContext * _Nullable ctx);

/* Pure-C real-time AudioDeviceIOProc (zero ObjC/Swift/locks/malloc). */
OSStatus lyre_rt_ioproc(
    AudioObjectID inDevice,
    const AudioTimeStamp * _Nonnull inNow,
    const AudioBufferList * _Nonnull inInputData,
    const AudioTimeStamp * _Nonnull inInputTime,
    AudioBufferList * _Nonnull outOutputData,
    const AudioTimeStamp * _Nonnull inOutputTime,
    void * _Nullable inClientData
);

/* ---- Pure-C Core Audio Kick Emitter for live PF-05 loopback latency probe ---- */

typedef struct LyreKickEvent {
    uint32_t kick_index;
    uint64_t write_host_ns;
    uint64_t present_host_ns;
} LyreKickEvent;

typedef struct LyreEmitterContext LyreEmitterContext;

LyreEmitterContext * _Nullable lyre_emitter_new(
    double sample_rate,
    uint32_t channels,
    uint32_t is_non_interleaved,
    double interval_sec,
    uint32_t total_kicks
);
void lyre_emitter_free(LyreEmitterContext * _Nullable ctx);
uint32_t lyre_emitter_is_done(const LyreEmitterContext * _Nullable ctx);
/* Poll newly emitted kick timestamps off the audio thread (lock-free). */
uint32_t lyre_emitter_pop_event(LyreEmitterContext * _Nullable ctx, LyreKickEvent * _Nonnull out_event);

OSStatus lyre_emitter_ioproc(
    AudioObjectID inDevice,
    const AudioTimeStamp * _Nonnull inNow,
    const AudioBufferList * _Nonnull inInputData,
    const AudioTimeStamp * _Nonnull inInputTime,
    AudioBufferList * _Nonnull outOutputData,
    const AudioTimeStamp * _Nonnull inOutputTime,
    void * _Nullable inClientData
);

#ifdef __cplusplus
}
#endif

#endif /* LYRELIGHT_S1_RT_IOPROC_H */
