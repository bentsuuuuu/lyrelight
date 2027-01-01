#ifndef LYRELIGHT_FFI_H
#define LYRELIGHT_FFI_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct LyrelightPcmRing LyrelightPcmRing;
typedef struct LyrelightDspEngine LyrelightDspEngine;

typedef struct LyrelightDspFrame {
    float envelope;
    float bass_energy;
    float mid_energy;
    float loudness;
    float spectral_flux;
    uint8_t beat_detected;
    uint8_t is_silent;
    uint8_t used_mid_fallback;
    uint8_t _pad;
    uint64_t frame_index;
} LyrelightDspFrame;

/// Current C ABI version.
uint32_t lyrelight_c_abi_version(void);

LyrelightPcmRing *lyrelight_rb_new(size_t capacity_samples);
void lyrelight_rb_free(LyrelightPcmRing *rb);

/// Push mono float32 PCM from the Core Audio IOProc. Wait-free; excess is dropped.
size_t lyrelight_rb_push_f32(
    LyrelightPcmRing *rb,
    const float *samples,
    size_t count,
    uint64_t host_time_ns
);

size_t lyrelight_rb_pop_f32(
    LyrelightPcmRing *rb,
    float *out_samples,
    size_t max_count,
    uint64_t *out_last_host_time_ns
);

size_t lyrelight_rb_available(const LyrelightPcmRing *rb);

LyrelightDspEngine *lyrelight_dsp_new(uint32_t sample_rate);
void lyrelight_dsp_free(LyrelightDspEngine *engine);
void lyrelight_dsp_reset(LyrelightDspEngine *engine);
void lyrelight_dsp_set_attack_release(
    LyrelightDspEngine *engine,
    float attack_ms,
    float release_ms
);

/// Drain available PCM from the ring into DSP. Returns hops executed.
uint32_t lyrelight_dsp_drain_rb(
    LyrelightDspEngine *engine,
    LyrelightPcmRing *rb,
    LyrelightDspFrame *out_frame,
    uint64_t *out_last_host_time_ns
);

uint64_t lyrelight_dsp_alloc_violations(void);

#ifdef __cplusplus
}
#endif

#endif /* LYRELIGHT_FFI_H */
