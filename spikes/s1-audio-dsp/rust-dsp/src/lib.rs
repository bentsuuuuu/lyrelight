pub mod dsp;
pub mod eval;
pub mod ring_buffer;

use assert_no_alloc::{assert_no_alloc, AllocDisabler};
use std::slice;

use crate::dsp::{DspEngine, LyreDspConfig, LyreDspFrameResult};
use crate::ring_buffer::SpscRingBuffer;

#[global_allocator]
static ALLOC_DISABLER: AllocDisabler = AllocDisabler;

/// Opaque C ABI handle for the lock-free SPSC ring buffer.
pub struct LyreRingBuffer {
    inner: SpscRingBuffer,
}

/// Opaque C ABI handle for the Rust DSP engine.
pub struct LyreDspEngine {
    inner: DspEngine,
}

#[no_mangle]
pub extern "C" fn lyre_dsp_default_config(sample_rate: u32) -> LyreDspConfig {
    LyreDspConfig::default_for_sample_rate(sample_rate)
}

#[no_mangle]
pub extern "C" fn lyre_rb_new(capacity_samples: usize) -> *mut LyreRingBuffer {
    Box::into_raw(Box::new(LyreRingBuffer {
        inner: SpscRingBuffer::new(capacity_samples),
    }))
}

#[no_mangle]
pub unsafe extern "C" fn lyre_rb_free(rb: *mut LyreRingBuffer) {
    if !rb.is_null() {
        drop(Box::from_raw(rb));
    }
}

/// Real-time safe push called directly from the Core Audio IOProc.
/// Guarded by `assert_no_alloc` (PF-08).
#[no_mangle]
pub unsafe extern "C" fn lyre_rb_push_f32(
    rb: *mut LyreRingBuffer,
    samples: *const f32,
    count: usize,
    host_time_ns: u64,
) -> usize {
    if rb.is_null() || samples.is_null() || count == 0 {
        return 0;
    }
    let rb_ref = &(*rb).inner;
    let slice = slice::from_raw_parts(samples, count);
    assert_no_alloc(|| rb_ref.push_slice(slice, host_time_ns))
}

/// Real-time safe pop called on the DSP consumer thread.
/// Guarded by `assert_no_alloc` (PF-08).
#[no_mangle]
pub unsafe extern "C" fn lyre_rb_pop_f32(
    rb: *mut LyreRingBuffer,
    out_samples: *mut f32,
    max_count: usize,
    out_last_host_time_ns: *mut u64,
) -> usize {
    if rb.is_null() || out_samples.is_null() || max_count == 0 {
        return 0;
    }
    let rb_ref = &(*rb).inner;
    let out = slice::from_raw_parts_mut(out_samples, max_count);
    let (read, ts) = assert_no_alloc(|| rb_ref.pop_slice(out));
    if !out_last_host_time_ns.is_null() {
        *out_last_host_time_ns = ts;
    }
    read
}

#[no_mangle]
pub unsafe extern "C" fn lyre_rb_available(rb: *const LyreRingBuffer) -> usize {
    if rb.is_null() {
        return 0;
    }
    (*rb).inner.available()
}

#[no_mangle]
pub unsafe extern "C" fn lyre_rb_dropped(rb: *const LyreRingBuffer) -> u64 {
    if rb.is_null() {
        return 0;
    }
    (*rb).inner.dropped()
}

#[no_mangle]
pub unsafe extern "C" fn lyre_rb_total_pushed(rb: *const LyreRingBuffer) -> u64 {
    if rb.is_null() {
        return 0;
    }
    (*rb).inner.total_pushed()
}

#[no_mangle]
pub extern "C" fn lyre_dsp_new(config: LyreDspConfig) -> *mut LyreDspEngine {
    Box::into_raw(Box::new(LyreDspEngine {
        inner: DspEngine::new(config),
    }))
}

#[no_mangle]
pub unsafe extern "C" fn lyre_dsp_free(engine: *mut LyreDspEngine) {
    if !engine.is_null() {
        drop(Box::from_raw(engine));
    }
}

#[no_mangle]
pub unsafe extern "C" fn lyre_dsp_reset(engine: *mut LyreDspEngine) {
    if !engine.is_null() {
        assert_no_alloc(|| (*engine).inner.reset());
    }
}

#[no_mangle]
pub unsafe extern "C" fn lyre_dsp_push_samples(
    engine: *mut LyreDspEngine,
    mono_samples: *const f32,
    count: usize,
    out_result: *mut LyreDspFrameResult,
) -> u32 {
    if engine.is_null() || mono_samples.is_null() || count == 0 {
        return 0;
    }
    let eng = &mut (*engine).inner;
    let slice = slice::from_raw_parts(mono_samples, count);
    let (hops, res) = assert_no_alloc(|| eng.push_samples(slice));
    if hops > 0 && !out_result.is_null() {
        *out_result = res;
    }
    hops
}

#[no_mangle]
pub unsafe extern "C" fn lyre_dsp_drain_rb(
    engine: *mut LyreDspEngine,
    rb: *mut LyreRingBuffer,
    out_result: *mut LyreDspFrameResult,
    out_last_host_time_ns: *mut u64,
) -> u32 {
    if engine.is_null() || rb.is_null() {
        return 0;
    }
    let eng = &mut (*engine).inner;
    let rb_ref = &(*rb).inner;
    let (hops, res, ts) = assert_no_alloc(|| eng.drain_ring_buffer(rb_ref));
    if hops > 0 && !out_result.is_null() {
        *out_result = res;
    }
    if !out_last_host_time_ns.is_null() {
        *out_last_host_time_ns = ts;
    }
    hops
}

#[no_mangle]
pub extern "C" fn lyre_dsp_alloc_violations() -> u64 {
    assert_no_alloc::violation_count() as u64
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ring_buffer_and_dsp_are_zero_alloc_under_assert_no_alloc() {
        let rb = SpscRingBuffer::new(4096);
        let mut engine = DspEngine::new(LyreDspConfig::default_for_sample_rate(48_000));
        let input = [0.25f32; 256];

        let before = assert_no_alloc::violation_count();
        for i in 0..200u64 {
            assert_no_alloc(|| {
                let written = rb.push_slice(&input, i * 5_333_333);
                assert_eq!(written, 256);
                let (hops, _res, _ts) = engine.drain_ring_buffer(&rb);
                assert_eq!(hops, 1);
            });
        }
        let after = assert_no_alloc::violation_count();
        assert_eq!(
            after - before,
            0,
            "RT push + DSP drain must perform zero heap allocations"
        );
    }

    #[test]
    fn assert_no_alloc_guard_is_active_and_catches_intentional_alloc() {
        let before = assert_no_alloc::violation_count();
        assert_no_alloc(|| {
            let v: Vec<u8> = Vec::with_capacity(64);
            std::hint::black_box(&v);
        });
        let after = assert_no_alloc::violation_count();
        assert!(
            after > before,
            "assert_no_alloc must be active (not compiled out) and catch heap allocations"
        );
    }

    #[test]
    fn ring_buffer_wraparound_and_drop_accounting() {
        let rb = SpscRingBuffer::new(256);
        assert_eq!(rb.capacity(), 256);

        let chunk: Vec<f32> = (0..200).map(|i| i as f32).collect();
        assert_eq!(rb.push_slice(&chunk, 1000), 200);
        // Second push overflows: only 56 fit, 144 dropped
        assert_eq!(rb.push_slice(&chunk, 2000), 56);
        assert_eq!(rb.dropped(), 144);

        let mut out = [0.0f32; 256];
        let (n, ts) = rb.pop_slice(&mut out);
        assert_eq!(n, 256);
        assert_eq!(ts, 2000);
        assert_eq!(out[0], 0.0);
        assert_eq!(out[199], 199.0);
        assert_eq!(out[200], 0.0);
        assert_eq!(out[255], 55.0);
    }

    #[test]
    fn multi_hop_drain_preserves_beats_and_zero_allocs() {
        let rb = SpscRingBuffer::new(4096);
        let mut engine = DspEngine::new(LyreDspConfig::default_for_sample_rate(48_000));

        // Synthesize 2s containing a kick at t=0.5s, fed in 512-sample (2-hop) chunks
        let sr = 48_000usize;
        let mut samples = vec![0.0f32; sr * 2];
        let start = sr / 2;
        let mut phase = 0.0f32;
        for i in 0..(sr / 7) {
            let t = i as f32 / sr as f32;
            let freq = 55.0 + 85.0 * (-t / 0.025).exp();
            phase += 2.0 * std::f32::consts::PI * freq / sr as f32;
            samples[start + i] = 0.85 * (-t / 0.09).exp() * phase.sin();
        }

        let before = assert_no_alloc::violation_count();
        let mut beats = 0u32;
        for (idx, chunk) in samples.chunks(512).enumerate() {
            assert_no_alloc(|| {
                rb.push_slice(chunk, idx as u64 * 10_666_667);
                let (hops, res, _ts) = engine.drain_ring_buffer(&rb);
                assert!(hops >= 1);
                if res.beat_detected != 0 {
                    beats += 1;
                }
            });
        }
        assert_eq!(assert_no_alloc::violation_count() - before, 0);
        assert_eq!(beats, 1, "512-sample multi-hop drain must preserve the single kick beat");
    }
}
