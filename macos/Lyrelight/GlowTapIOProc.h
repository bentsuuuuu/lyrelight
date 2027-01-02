#ifndef LYRELIGHT_GLOW_TAP_IOPROC_H
#define LYRELIGHT_GLOW_TAP_IOPROC_H

#include <CoreAudio/CoreAudio.h>
#include <stdint.h>
#include "lyrelight_ffi.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef struct LyrelightTapContext LyrelightTapContext;

typedef struct LyrelightTapSnapshot {
    uint64_t callback_count;
    uint64_t frames_captured;
    uint64_t frames_dropped;
} LyrelightTapSnapshot;

uint64_t lyrelight_mach_now_ns(void);

LyrelightTapContext *lyrelight_tap_ctx_new(
    LyrelightPcmRing *rb,
    uint32_t channels,
    uint32_t is_non_interleaved,
    uint32_t tap_buffer_offset
);
void lyrelight_tap_ctx_set_active(LyrelightTapContext *ctx, uint32_t active);
void lyrelight_tap_ctx_snapshot(const LyrelightTapContext *ctx, LyrelightTapSnapshot *out);
void lyrelight_tap_ctx_free(LyrelightTapContext *ctx);

/// Pure-C real-time IOProc. No allocation, no lock, no I/O, no ObjC/Swift.
OSStatus lyrelight_tap_ioproc(
    AudioObjectID inDevice,
    const AudioTimeStamp *inNow,
    const AudioBufferList *inInputData,
    const AudioTimeStamp *inInputTime,
    AudioBufferList *outOutputData,
    const AudioTimeStamp *inOutputTime,
    void *inClientData
);

#ifdef __cplusplus
}
#endif

#endif /* LYRELIGHT_GLOW_TAP_IOPROC_H */
