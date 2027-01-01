#ifndef LYRELIGHT_S1_DSP_H
#define LYRELIGHT_S1_DSP_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct LyreRingBuffer LyreRingBuffer;
typedef struct LyreDspEngine LyreDspEngine;

typedef struct LyreDspConfig {
    uint32_t sample_rate;
    uint32_t window_size;
    uint32_t fft_size;
    uint32_t hop_size;
    float bass_low_hz;
    float bass_high_hz;
    uint32_t flux_window_frames;
    float threshold_multiplier;
    float threshold_offset;
    float log_compression;
    float min_beat_interval_ms;
    float attack_ms;
    float release_ms;
    float silence_db;
} LyreDspConfig;

typedef struct LyreDspFrameResult {
    float envelope;
    float bass_energy;
    float spectral_flux;
    float adaptive_threshold;
    float rms_db;
    uint8_t beat_detected;
    uint8_t is_silent;
    uint8_t _pad[2];
    uint64_t frame_index;
    uint64_t process_time_ns;
} LyreDspFrameResult;

/* Default SRS-aligned Spike S1 configuration for the given sample rate. */
LyreDspConfig lyre_dsp_default_config(uint32_t sample_rate);

/* Lock-free SPSC float32 ring buffer (RT-safe push/pop, guarded by assert_no_alloc). */
LyreRingBuffer *lyre_rb_new(size_t capacity_samples);
void lyre_rb_free(LyreRingBuffer *rb);

/* Push mono float32 PCM samples from the Core Audio real-time IOProc thread.
 * Returns number of samples written (excess is dropped, never blocks or allocates). */
size_t lyre_rb_push_f32(
    LyreRingBuffer *rb,
    const float *samples,
    size_t count,
    uint64_t host_time_ns
);

/* Pop mono float32 PCM samples on the DSP consumer thread.
 * Writes the latest capture host_time_ns into out_last_host_time_ns if non-NULL. */
size_t lyre_rb_pop_f32(
    LyreRingBuffer *rb,
    float *out_samples,
    size_t max_count,
    uint64_t *out_last_host_time_ns
);

size_t lyre_rb_available(const LyreRingBuffer *rb);
uint64_t lyre_rb_dropped(const LyreRingBuffer *rb);
uint64_t lyre_rb_total_pushed(const LyreRingBuffer *rb);

/* Rust DSP engine (pre-allocated in lyre_dsp_new; hot path guarded by assert_no_alloc). */
LyreDspEngine *lyre_dsp_new(LyreDspConfig config);
void lyre_dsp_free(LyreDspEngine *engine);
void lyre_dsp_reset(LyreDspEngine *engine);

/* Push mono float32 samples directly into the DSP engine.
 * Returns number of FFT hops executed; if > 0 and out_result != NULL, writes latest frame result. */
uint32_t lyre_dsp_push_samples(
    LyreDspEngine *engine,
    const float *mono_samples,
    size_t count,
    LyreDspFrameResult *out_result
);

/* Drain available samples from ring buffer into DSP engine in a single RT-safe FFI call.
 * Returns number of FFT hops executed; writes latest result and latest capture host_time_ns. */
uint32_t lyre_dsp_drain_rb(
    LyreDspEngine *engine,
    LyreRingBuffer *rb,
    LyreDspFrameResult *out_result,
    uint64_t *out_last_host_time_ns
);

/* Total heap-allocation violations observed inside assert_no_alloc RT-guarded regions. */
uint64_t lyre_dsp_alloc_violations(void);

#ifdef __cplusplus
}
#endif

#endif /* LYRELIGHT_S1_DSP_H */
