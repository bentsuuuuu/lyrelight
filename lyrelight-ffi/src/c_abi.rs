//! C ABI surface. The Core Audio IOProc stays on this path.
//! PCM never crosses UniFFI.

use std::slice;

use assert_no_alloc::assert_no_alloc;
use lyrelight_core::dsp::{DspConfig, DspEngine, DspFrame};
use lyrelight_core::ring::SpscRingBuffer;

/// ABI version for the C surface. Increment when the C layout changes.
pub const LYRELIGHT_C_ABI_VERSION: u32 = 2;

/// Opaque C ABI handle for the lock-free SPSC ring buffer.
pub struct LyrelightPcmRing {
    inner: SpscRingBuffer,
}

/// Opaque C ABI handle for the Rust DSP engine.
pub struct LyrelightDspEngine {
    inner: DspEngine,
}

/// Latest DSP frame, C layout. PCM is not included.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct LyrelightDspFrame {
    pub envelope: f32,
    pub bass_energy: f32,
    pub mid_energy: f32,
    pub loudness: f32,
    pub spectral_flux: f32,
    pub beat_detected: u8,
    pub is_silent: u8,
    pub used_mid_fallback: u8,
    pub _pad: u8,
    pub frame_index: u64,
}

impl From<DspFrame> for LyrelightDspFrame {
    fn from(value: DspFrame) -> Self {
        Self {
            envelope: value.envelope,
            bass_energy: value.bass_energy,
            mid_energy: value.mid_energy,
            loudness: value.loudness,
            spectral_flux: value.spectral_flux,
            beat_detected: u8::from(value.beat_detected),
            is_silent: u8::from(value.is_silent),
            used_mid_fallback: u8::from(value.used_mid_fallback),
            _pad: 0,
            frame_index: value.frame_index,
        }
    }
}

#[cfg(debug_assertions)]
#[global_allocator]
static ALLOC_DISABLER: assert_no_alloc::AllocDisabler = assert_no_alloc::AllocDisabler;

/// C ABI version, callable from C and from the Swift bridging header.
#[no_mangle]
pub extern "C" fn lyrelight_c_abi_version() -> u32 {
    LYRELIGHT_C_ABI_VERSION
}

#[no_mangle]
pub extern "C" fn lyrelight_rb_new(capacity_samples: usize) -> *mut LyrelightPcmRing {
    Box::into_raw(Box::new(LyrelightPcmRing {
        inner: SpscRingBuffer::new(capacity_samples),
    }))
}

/// # Safety
/// `rb` must be a pointer returned by `lyrelight_rb_new`, or null.
#[no_mangle]
pub unsafe extern "C" fn lyrelight_rb_free(rb: *mut LyrelightPcmRing) {
    if !rb.is_null() {
        drop(Box::from_raw(rb));
    }
}

/// Real-time safe push from the Core Audio IOProc. Guarded in debug (PF-08).
///
/// # Safety
/// `rb` and `samples` must be valid for `count` samples when non-null.
#[no_mangle]
pub unsafe extern "C" fn lyrelight_rb_push_f32(
    rb: *mut LyrelightPcmRing,
    samples: *const f32,
    count: usize,
    host_time_ns: u64,
) -> usize {
    if rb.is_null() || samples.is_null() || count == 0 {
        return 0;
    }
    let rb_ref = &(*rb).inner;
    let slice = slice::from_raw_parts(samples, count);
    #[cfg(debug_assertions)]
    {
        assert_no_alloc(|| rb_ref.push_slice(slice, host_time_ns))
    }
    #[cfg(not(debug_assertions))]
    {
        rb_ref.push_slice(slice, host_time_ns)
    }
}

/// # Safety
/// `rb` and `out_samples` must be valid when non-null.
#[no_mangle]
pub unsafe extern "C" fn lyrelight_rb_pop_f32(
    rb: *mut LyrelightPcmRing,
    out_samples: *mut f32,
    max_count: usize,
    out_last_host_time_ns: *mut u64,
) -> usize {
    if rb.is_null() || out_samples.is_null() || max_count == 0 {
        return 0;
    }
    let rb_ref = &(*rb).inner;
    let out = slice::from_raw_parts_mut(out_samples, max_count);
    let (read, ts) = {
        #[cfg(debug_assertions)]
        {
            assert_no_alloc(|| rb_ref.pop_slice(out))
        }
        #[cfg(not(debug_assertions))]
        {
            rb_ref.pop_slice(out)
        }
    };
    if !out_last_host_time_ns.is_null() {
        *out_last_host_time_ns = ts;
    }
    read
}

/// # Safety
/// `rb` must be a live ring pointer or null.
#[no_mangle]
pub unsafe extern "C" fn lyrelight_rb_available(rb: *const LyrelightPcmRing) -> usize {
    if rb.is_null() {
        0
    } else {
        (*rb).inner.available()
    }
}

#[no_mangle]
pub extern "C" fn lyrelight_dsp_new(sample_rate: u32) -> *mut LyrelightDspEngine {
    Box::into_raw(Box::new(LyrelightDspEngine {
        inner: DspEngine::new(DspConfig::default_for_sample_rate(sample_rate)),
    }))
}

/// # Safety
/// `engine` must be a pointer returned by `lyrelight_dsp_new`, or null.
#[no_mangle]
pub unsafe extern "C" fn lyrelight_dsp_free(engine: *mut LyrelightDspEngine) {
    if !engine.is_null() {
        drop(Box::from_raw(engine));
    }
}

/// # Safety
/// `engine` must be a live DSP pointer or null.
#[no_mangle]
pub unsafe extern "C" fn lyrelight_dsp_reset(engine: *mut LyrelightDspEngine) {
    if !engine.is_null() {
        (*engine).inner.reset();
    }
}

/// # Safety
/// `engine` must be a live DSP pointer or null.
#[no_mangle]
pub unsafe extern "C" fn lyrelight_dsp_set_attack_release(
    engine: *mut LyrelightDspEngine,
    attack_ms: f32,
    release_ms: f32,
) {
    if !engine.is_null() {
        (*engine).inner.set_attack_release(attack_ms, release_ms);
    }
}

/// Drain the ring into DSP. Envelope crosses this C ABI; PCM does not cross UniFFI.
///
/// # Safety
/// Pointers must be live when non-null.
#[no_mangle]
pub unsafe extern "C" fn lyrelight_dsp_drain_rb(
    engine: *mut LyrelightDspEngine,
    rb: *mut LyrelightPcmRing,
    out_frame: *mut LyrelightDspFrame,
    out_last_host_time_ns: *mut u64,
) -> u32 {
    if engine.is_null() || rb.is_null() {
        return 0;
    }
    let eng = &mut (*engine).inner;
    let rb_ref = &(*rb).inner;
    let (hops, frame, ts) = {
        #[cfg(debug_assertions)]
        {
            assert_no_alloc(|| eng.drain_ring(rb_ref))
        }
        #[cfg(not(debug_assertions))]
        {
            eng.drain_ring(rb_ref)
        }
    };
    if hops > 0 && !out_frame.is_null() {
        *out_frame = frame.into();
    }
    if !out_last_host_time_ns.is_null() {
        *out_last_host_time_ns = ts;
    }
    hops
}

#[no_mangle]
pub extern "C" fn lyrelight_dsp_alloc_violations() -> u64 {
    assert_no_alloc::violation_count() as u64
}
