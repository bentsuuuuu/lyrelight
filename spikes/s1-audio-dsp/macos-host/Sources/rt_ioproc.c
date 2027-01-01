#include "rt_ioproc.h"

#include <mach/mach_time.h>
#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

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

uint64_t lyre_host_time_to_ns(uint64_t host_time) {
    ensure_timebase();
    __uint128_t scaled = ((__uint128_t)host_time * (__uint128_t)g_timebase.numer) /
                         (__uint128_t)g_timebase.denom;
    return (uint64_t)scaled;
}

uint64_t lyre_mach_now_ns(void) {
    return lyre_host_time_to_ns(mach_absolute_time());
}

/* ---- Capture RT IOProc ---- */

struct LyreRtContext {
    LyreRingBuffer *rb;
    uint32_t channels;
    uint32_t is_non_interleaved;
    uint32_t tap_buffer_offset;
    uint32_t timebase_numer;
    uint32_t timebase_denom;

    _Atomic uint32_t active;
    _Atomic uint64_t callback_count;
    _Atomic uint64_t frames_captured;
    _Atomic uint64_t frames_dropped;
    _Atomic uint64_t last_callback_host_ns;
    _Atomic uint64_t max_callback_duration_ns;
    _Atomic uint64_t total_callback_duration_ns;
    _Atomic uint64_t non_zero_callbacks;
    _Atomic uint32_t peak_abs_bits;
};

static inline uint64_t scale_ticks_ns(uint64_t ticks, uint32_t numer, uint32_t denom) {
    __uint128_t scaled = ((__uint128_t)ticks * (__uint128_t)numer) / (__uint128_t)denom;
    return (uint64_t)scaled;
}

LyreRtContext *lyre_rt_ctx_new(
    LyreRingBuffer *rb,
    uint32_t channels,
    uint32_t is_non_interleaved,
    uint32_t tap_buffer_offset
) {
    ensure_timebase();
    LyreRtContext *ctx = (LyreRtContext *)calloc(1, sizeof(LyreRtContext));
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

void lyre_rt_ctx_set_active(LyreRtContext *ctx, uint32_t active) {
    if (ctx) {
        atomic_store_explicit(&ctx->active, active ? 1 : 0, memory_order_release);
    }
}

void lyre_rt_ctx_reset_stats(LyreRtContext *ctx) {
    if (!ctx) return;
    atomic_store_explicit(&ctx->callback_count, 0, memory_order_relaxed);
    atomic_store_explicit(&ctx->frames_captured, 0, memory_order_relaxed);
    atomic_store_explicit(&ctx->frames_dropped, 0, memory_order_relaxed);
    atomic_store_explicit(&ctx->last_callback_host_ns, 0, memory_order_relaxed);
    atomic_store_explicit(&ctx->max_callback_duration_ns, 0, memory_order_relaxed);
    atomic_store_explicit(&ctx->total_callback_duration_ns, 0, memory_order_relaxed);
    atomic_store_explicit(&ctx->non_zero_callbacks, 0, memory_order_relaxed);
    atomic_store_explicit(&ctx->peak_abs_bits, 0, memory_order_relaxed);
}

void lyre_rt_ctx_snapshot(const LyreRtContext *ctx, LyreRtSnapshot *out) {
    if (!ctx || !out) return;
    uint64_t cbs = atomic_load_explicit(&ctx->callback_count, memory_order_acquire);
    uint64_t total_dur = atomic_load_explicit(&ctx->total_callback_duration_ns, memory_order_relaxed);
    out->callback_count = cbs;
    out->frames_captured = atomic_load_explicit(&ctx->frames_captured, memory_order_relaxed);
    out->frames_dropped = atomic_load_explicit(&ctx->frames_dropped, memory_order_relaxed);
    out->last_callback_host_ns = atomic_load_explicit(&ctx->last_callback_host_ns, memory_order_relaxed);
    out->max_callback_duration_ns = atomic_load_explicit(&ctx->max_callback_duration_ns, memory_order_relaxed);
    out->avg_callback_duration_ns = cbs > 0 ? (total_dur / cbs) : 0;
    out->non_zero_callbacks = atomic_load_explicit(&ctx->non_zero_callbacks, memory_order_relaxed);
    uint32_t bits = atomic_load_explicit(&ctx->peak_abs_bits, memory_order_relaxed);
    float peak = 0.0f;
    memcpy(&peak, &bits, sizeof(float));
    out->peak_abs = peak;
}

void lyre_rt_ctx_free(LyreRtContext *ctx) {
    free(ctx);
}

/* Pure-C real-time audio callback:
 * - Zero Objective-C / Swift runtime calls
 * - Zero heap allocations (fixed stack buffer + assert_no_alloc-guarded Rust push)
 * - Zero locks / mutexes / I/O
 */
OSStatus lyre_rt_ioproc(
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

    LyreRtContext *ctx = (LyreRtContext *)inClientData;
    if (!ctx || !atomic_load_explicit(&ctx->active, memory_order_acquire) || !inInputData) {
        return noErr;
    }

    uint64_t t_start_ticks = mach_absolute_time();
    uint64_t host_ns = scale_ticks_ns(t_start_ticks, ctx->timebase_numer, ctx->timebase_denom);

    uint32_t num_buffers = inInputData->mNumberBuffers;
    if (num_buffers == 0) {
        return noErr;
    }

    float mono_chunk[1024];
    float local_peak = 0.0f;
    uint64_t total_frames = 0;
    uint64_t total_written = 0;

    /* Skip input buffers belonging to a duplex clock subdevice (e.g., BlackHole/USB interface). */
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
            if (n > 1024) n = 1024;
            for (uint32_t i = 0; i < n; i++) {
                float sum = 0.0f;
                const float *frame_ptr = src + ((size_t)(offset + i) * ch);
                for (uint32_t c = 0; c < ch; c++) {
                    sum += frame_ptr[c];
                }
                float m = sum * inv_ch;
                mono_chunk[i] = m;
                float a = fabsf(m);
                if (a > local_peak) local_peak = a;
            }
            total_written += lyre_rb_push_f32(ctx->rb, mono_chunk, n, host_ns);
            total_frames += n;
            offset += n;
        }
    } else {
        /* Non-interleaved tap buffers starting at `start_buf` */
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
            if (n > 1024) n = 1024;
            for (uint32_t i = 0; i < n; i++) {
                float sum = 0.0f;
                for (uint32_t b = start_buf; b < num_buffers; b++) {
                    const float *ch_data = (const float *)inInputData->mBuffers[b].mData;
                    if (ch_data &&
                        inInputData->mBuffers[b].mDataByteSize >= frame_count * sizeof(float)) {
                        sum += ch_data[offset + i];
                    }
                }
                float m = sum * inv_ch;
                mono_chunk[i] = m;
                float a = fabsf(m);
                if (a > local_peak) local_peak = a;
            }
            total_written += lyre_rb_push_f32(ctx->rb, mono_chunk, n, host_ns);
            total_frames += n;
            offset += n;
        }
    }

    uint64_t t_end_ticks = mach_absolute_time();
    uint64_t dur_ns = scale_ticks_ns(t_end_ticks - t_start_ticks, ctx->timebase_numer, ctx->timebase_denom);

    atomic_fetch_add_explicit(&ctx->callback_count, 1, memory_order_relaxed);
    atomic_fetch_add_explicit(&ctx->frames_captured, total_frames, memory_order_relaxed);
    if (total_frames > total_written) {
        atomic_fetch_add_explicit(&ctx->frames_dropped, total_frames - total_written, memory_order_relaxed);
    }
    atomic_store_explicit(&ctx->last_callback_host_ns, host_ns, memory_order_relaxed);
    atomic_fetch_add_explicit(&ctx->total_callback_duration_ns, dur_ns, memory_order_relaxed);

    if (local_peak > 1e-5f) {
        atomic_fetch_add_explicit(&ctx->non_zero_callbacks, 1, memory_order_relaxed);
    }

    uint32_t peak_bits = 0;
    memcpy(&peak_bits, &local_peak, sizeof(float));
    atomic_store_explicit(&ctx->peak_abs_bits, peak_bits, memory_order_relaxed);

    uint64_t prev_max = atomic_load_explicit(&ctx->max_callback_duration_ns, memory_order_relaxed);
    while (dur_ns > prev_max &&
           !atomic_compare_exchange_weak_explicit(
               &ctx->max_callback_duration_ns, &prev_max, dur_ns,
               memory_order_relaxed, memory_order_relaxed)) {
    }

    return noErr;
}

/* ---- Pure-C Kick Emitter IOProc for Live PF-05 Latency Measurement ---- */

#define LYRE_EMITTER_QUEUE_CAP 64

struct LyreEmitterContext {
    double sample_rate;
    uint32_t channels;
    uint32_t is_non_interleaved;
    uint32_t timebase_numer;
    uint32_t timebase_denom;

    uint64_t interval_samples;
    uint64_t next_kick_sample;
    uint64_t sample_cursor;
    uint32_t kicks_emitted;
    uint32_t total_kicks;

    /* Active kick synthesizer state (RT-thread only) */
    uint32_t kick_active;
    uint32_t kick_pos;
    uint32_t kick_len;
    float kick_phase;

    /* Lock-free SPSC event queue from IOProc -> emitter main thread */
    LyreKickEvent events[LYRE_EMITTER_QUEUE_CAP];
    _Atomic uint32_t ev_write;
    _Atomic uint32_t ev_read;
    _Atomic uint32_t done;
};

LyreEmitterContext *lyre_emitter_new(
    double sample_rate,
    uint32_t channels,
    uint32_t is_non_interleaved,
    double interval_sec,
    uint32_t total_kicks
) {
    ensure_timebase();
    LyreEmitterContext *ctx = (LyreEmitterContext *)calloc(1, sizeof(LyreEmitterContext));
    if (!ctx) return NULL;
    ctx->sample_rate = sample_rate > 0.0 ? sample_rate : 48000.0;
    ctx->channels = channels > 0 ? channels : 2;
    ctx->is_non_interleaved = is_non_interleaved;
    ctx->timebase_numer = g_timebase.numer;
    ctx->timebase_denom = g_timebase.denom;
    ctx->interval_samples = (uint64_t)(ctx->sample_rate * (interval_sec > 0.2 ? interval_sec : 1.0));
    /* First kick after 0.6s warmup */
    ctx->next_kick_sample = (uint64_t)(ctx->sample_rate * 0.6);
    ctx->total_kicks = total_kicks > 0 ? total_kicks : 10;
    ctx->kick_len = (uint32_t)(ctx->sample_rate * 0.14);
    return ctx;
}

void lyre_emitter_free(LyreEmitterContext *ctx) {
    free(ctx);
}

uint32_t lyre_emitter_is_done(const LyreEmitterContext *ctx) {
    if (!ctx) return 1;
    return atomic_load_explicit(&ctx->done, memory_order_acquire);
}

uint32_t lyre_emitter_pop_event(LyreEmitterContext *ctx, LyreKickEvent *out_event) {
    if (!ctx || !out_event) return 0;
    uint32_t r = atomic_load_explicit(&ctx->ev_read, memory_order_relaxed);
    uint32_t w = atomic_load_explicit(&ctx->ev_write, memory_order_acquire);
    if (r == w) return 0;
    *out_event = ctx->events[r % LYRE_EMITTER_QUEUE_CAP];
    atomic_store_explicit(&ctx->ev_read, r + 1, memory_order_release);
    return 1;
}

OSStatus lyre_emitter_ioproc(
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
    (void)inInputData;
    (void)inInputTime;

    LyreEmitterContext *ctx = (LyreEmitterContext *)inClientData;
    if (!ctx || !outOutputData || outOutputData->mNumberBuffers == 0) {
        return noErr;
    }

    uint64_t write_ns = scale_ticks_ns(mach_absolute_time(), ctx->timebase_numer, ctx->timebase_denom);
    uint64_t present_base_ns = write_ns;
    if (inOutputTime && (inOutputTime->mFlags & kAudioTimeStampHostTimeValid)) {
        present_base_ns = scale_ticks_ns(inOutputTime->mHostTime, ctx->timebase_numer, ctx->timebase_denom);
    }

    uint32_t num_buffers = outOutputData->mNumberBuffers;
    uint32_t frame_count = 0;
    if (num_buffers == 1) {
        uint32_t ch = outOutputData->mBuffers[0].mNumberChannels > 0 ? outOutputData->mBuffers[0].mNumberChannels : ctx->channels;
        frame_count = outOutputData->mBuffers[0].mDataByteSize / (uint32_t)(sizeof(float) * ch);
    } else {
        frame_count = outOutputData->mBuffers[0].mDataByteSize / (uint32_t)sizeof(float);
    }

    double sr = ctx->sample_rate;
    const float two_pi = 6.28318530718f;

    for (uint32_t i = 0; i < frame_count; i++) {
        if (ctx->kicks_emitted < ctx->total_kicks && ctx->sample_cursor == ctx->next_kick_sample) {
            ctx->kick_active = 1;
            ctx->kick_pos = 0;
            ctx->kick_phase = 0.0f;
            ctx->kicks_emitted += 1;
            ctx->next_kick_sample += ctx->interval_samples;

            uint64_t sample_offset_ns = (uint64_t)((double)i * 1e9 / sr);
            uint32_t w = atomic_load_explicit(&ctx->ev_write, memory_order_relaxed);
            uint32_t r = atomic_load_explicit(&ctx->ev_read, memory_order_acquire);
            if ((w - r) < LYRE_EMITTER_QUEUE_CAP) {
                LyreKickEvent ev;
                ev.kick_index = ctx->kicks_emitted;
                ev.write_host_ns = write_ns;
                ev.present_host_ns = present_base_ns + sample_offset_ns;
                ctx->events[w % LYRE_EMITTER_QUEUE_CAP] = ev;
                atomic_store_explicit(&ctx->ev_write, w + 1, memory_order_release);
            }
        }

        float sample = 0.0f;
        if (ctx->kick_active) {
            float t = (float)ctx->kick_pos / (float)sr;
            float freq = 55.0f + 85.0f * expf(-t / 0.025f);
            ctx->kick_phase += two_pi * freq / (float)sr;
            float env = expf(-t / 0.09f);
            sample = 0.72f * env * sinf(ctx->kick_phase);
            ctx->kick_pos += 1;
            if (ctx->kick_pos >= ctx->kick_len) {
                ctx->kick_active = 0;
            }
        }

        if (num_buffers == 1) {
            uint32_t ch = outOutputData->mBuffers[0].mNumberChannels > 0 ? outOutputData->mBuffers[0].mNumberChannels : ctx->channels;
            float *dst = (float *)outOutputData->mBuffers[0].mData;
            for (uint32_t c = 0; c < ch; c++) {
                dst[(size_t)i * ch + c] = sample;
            }
        } else {
            for (uint32_t b = 0; b < num_buffers; b++) {
                float *dst = (float *)outOutputData->mBuffers[b].mData;
                if (dst) {
                    dst[i] = sample;
                }
            }
        }

        ctx->sample_cursor += 1;
    }

    if (ctx->kicks_emitted >= ctx->total_kicks && !ctx->kick_active) {
        /* Allow 0.4s tail after final kick before signalling done */
        if (ctx->sample_cursor > ctx->next_kick_sample - ctx->interval_samples + (uint64_t)(sr * 0.4)) {
            atomic_store_explicit(&ctx->done, 1, memory_order_release);
        }
    }

    return noErr;
}
