#include "GlowTapIOProc.h"

#include <mach/mach_time.h>
#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

struct LyrelightTapContext {
    LyrelightPcmRing *rb;
    uint32_t channels;
    uint32_t is_non_interleaved;
    uint32_t tap_buffer_offset;
    uint32_t timebase_numer;
    uint32_t timebase_denom;
    _Atomic uint32_t active;
    _Atomic uint64_t callback_count;
    _Atomic uint64_t frames_captured;
    _Atomic uint64_t frames_dropped;
};

static mach_timebase_info_data_t g_timebase = {0, 0};

static inline void ensure_timebase(void) {
    if (g_timebase.denom == 0) {
        mach_timebase_info(&g_timebase);
        if (g_timebase.denom == 0) {
            g_timebase.numer = 1;
            g_timebase.denom = 1;
        }
    }
}

uint64_t lyrelight_mach_now_ns(void) {
    ensure_timebase();
    __uint128_t scaled =
        ((__uint128_t)mach_absolute_time() * (__uint128_t)g_timebase.numer) /
        (__uint128_t)g_timebase.denom;
    return (uint64_t)scaled;
}

LyrelightTapContext *lyrelight_tap_ctx_new(
    LyrelightPcmRing *rb,
    uint32_t channels,
    uint32_t is_non_interleaved,
    uint32_t tap_buffer_offset
) {
    ensure_timebase();
    LyrelightTapContext *ctx = (LyrelightTapContext *)calloc(1, sizeof(LyrelightTapContext));
    if (!ctx) {
        return NULL;
    }
    ctx->rb = rb;
    ctx->channels = channels > 0 ? channels : 2;
    ctx->is_non_interleaved = is_non_interleaved;
    ctx->tap_buffer_offset = tap_buffer_offset;
    ctx->timebase_numer = g_timebase.numer;
    ctx->timebase_denom = g_timebase.denom;
    atomic_store_explicit(&ctx->active, 1, memory_order_release);
    return ctx;
}

void lyrelight_tap_ctx_set_active(LyrelightTapContext *ctx, uint32_t active) {
    if (ctx) {
        atomic_store_explicit(&ctx->active, active ? 1 : 0, memory_order_release);
    }
}

void lyrelight_tap_ctx_snapshot(const LyrelightTapContext *ctx, LyrelightTapSnapshot *out) {
    if (!ctx || !out) {
        return;
    }
    out->callback_count = atomic_load_explicit(&ctx->callback_count, memory_order_relaxed);
    out->frames_captured = atomic_load_explicit(&ctx->frames_captured, memory_order_relaxed);
    out->frames_dropped = atomic_load_explicit(&ctx->frames_dropped, memory_order_relaxed);
}

void lyrelight_tap_ctx_free(LyrelightTapContext *ctx) {
    free(ctx);
}

OSStatus lyrelight_tap_ioproc(
    AudioObjectID inDevice,
    const AudioTimeStamp *inNow,
    const AudioBufferList *inInputData,
    const AudioTimeStamp *inInputTime,
    AudioBufferList *outOutputData,
    const AudioTimeStamp *inOutputTime,
    void *inClientData
) {
    (void)inDevice;
    (void)inNow;
    (void)inInputTime;
    (void)outOutputData;
    (void)inOutputTime;

    LyrelightTapContext *ctx = (LyrelightTapContext *)inClientData;
    if (!ctx || !atomic_load_explicit(&ctx->active, memory_order_acquire) || !inInputData) {
        return noErr;
    }

    uint32_t num_buffers = inInputData->mNumberBuffers;
    if (num_buffers == 0) {
        return noErr;
    }

    uint64_t host_ns = lyrelight_mach_now_ns();
    float mono_chunk[1024];
    uint64_t total_frames = 0;
    uint64_t total_written = 0;

    uint32_t start_buf = ctx->tap_buffer_offset < num_buffers ? ctx->tap_buffer_offset : 0;
    uint32_t tap_bufs = num_buffers - start_buf;
    const AudioBuffer *first_ab = &inInputData->mBuffers[start_buf];

    if (tap_bufs == 1 || first_ab->mNumberChannels > 1) {
        const AudioBuffer *ab = first_ab;
        if (!ab->mData || ab->mDataByteSize == 0) {
            return noErr;
        }
        uint32_t ch = ab->mNumberChannels > 0 ? ab->mNumberChannels : ctx->channels;
        uint32_t sample_count = ab->mDataByteSize / (uint32_t)sizeof(float);
        uint32_t frame_count = ch > 0 ? (sample_count / ch) : 0;
        const float *src = (const float *)ab->mData;
        float inv_ch = ch > 0 ? (1.0f / (float)ch) : 1.0f;
        uint32_t offset = 0;
        while (offset < frame_count) {
            uint32_t n = frame_count - offset;
            if (n > 1024) {
                n = 1024;
            }
            for (uint32_t i = 0; i < n; i++) {
                float sum = 0.0f;
                const float *frame_ptr = src + ((size_t)(offset + i) * ch);
                for (uint32_t c = 0; c < ch; c++) {
                    sum += frame_ptr[c];
                }
                mono_chunk[i] = sum * inv_ch;
            }
            total_written += lyrelight_rb_push_f32(ctx->rb, mono_chunk, n, host_ns);
            total_frames += n;
            offset += n;
        }
    } else {
        const AudioBuffer *ab0 = first_ab;
        if (!ab0->mData || ab0->mDataByteSize == 0) {
            return noErr;
        }
        uint32_t frame_count = ab0->mDataByteSize / (uint32_t)sizeof(float);
        uint32_t valid_ch = 0;
        for (uint32_t b = start_buf; b < num_buffers; b++) {
            if (inInputData->mBuffers[b].mData &&
                inInputData->mBuffers[b].mDataByteSize >= frame_count * sizeof(float)) {
                valid_ch++;
            }
        }
        if (valid_ch == 0) {
            return noErr;
        }
        float inv_ch = 1.0f / (float)valid_ch;
        uint32_t offset = 0;
        while (offset < frame_count) {
            uint32_t n = frame_count - offset;
            if (n > 1024) {
                n = 1024;
            }
            for (uint32_t i = 0; i < n; i++) {
                float sum = 0.0f;
                for (uint32_t b = start_buf; b < num_buffers; b++) {
                    const float *ch_data = (const float *)inInputData->mBuffers[b].mData;
                    if (ch_data &&
                        inInputData->mBuffers[b].mDataByteSize >= frame_count * sizeof(float)) {
                        sum += ch_data[offset + i];
                    }
                }
                mono_chunk[i] = sum * inv_ch;
            }
            total_written += lyrelight_rb_push_f32(ctx->rb, mono_chunk, n, host_ns);
            total_frames += n;
            offset += n;
        }
    }

    atomic_fetch_add_explicit(&ctx->callback_count, 1, memory_order_relaxed);
    atomic_fetch_add_explicit(&ctx->frames_captured, total_frames, memory_order_relaxed);
    if (total_frames > total_written) {
        atomic_fetch_add_explicit(
            &ctx->frames_dropped, total_frames - total_written, memory_order_relaxed);
    }
    return noErr;
}
