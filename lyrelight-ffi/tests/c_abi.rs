use lyrelight_ffi::{
    lyrelight_c_abi_version, lyrelight_dsp_alloc_violations, lyrelight_dsp_drain_rb,
    lyrelight_dsp_free, lyrelight_dsp_new, lyrelight_rb_free, lyrelight_rb_new,
    lyrelight_rb_push_f32, LyrelightDspFrame,
};

#[test]
fn c_abi_version_is_two_with_the_ring_buffer() {
    assert_eq!(lyrelight_c_abi_version(), 2);
}

#[test]
fn ring_push_and_dsp_drain_stay_alloc_clean_in_debug() {
    unsafe {
        let rb = lyrelight_rb_new(4096);
        let dsp = lyrelight_dsp_new(48_000);
        let input = [0.25f32; 256];
        let before = lyrelight_dsp_alloc_violations();
        for i in 0..80u64 {
            let written = lyrelight_rb_push_f32(rb, input.as_ptr(), input.len(), i * 5_333_333);
            assert_eq!(written, 256);
            let mut frame = LyrelightDspFrame::default();
            let mut ts = 0u64;
            let hops = lyrelight_dsp_drain_rb(dsp, rb, &mut frame, &mut ts);
            assert_eq!(hops, 1);
        }
        let after = lyrelight_dsp_alloc_violations();
        assert_eq!(
            after - before,
            0,
            "RT push + DSP drain must perform zero heap allocations"
        );
        lyrelight_dsp_free(dsp);
        lyrelight_rb_free(rb);
    }
}

#[test]
fn assert_no_alloc_guard_catches_an_intentional_allocation() {
    let before = lyrelight_dsp_alloc_violations();
    assert_no_alloc::assert_no_alloc(|| {
        let v: Vec<u8> = Vec::with_capacity(64);
        std::hint::black_box(&v);
    });
    let after = lyrelight_dsp_alloc_violations();
    assert!(
        after > before,
        "assert_no_alloc must be active and catch heap allocations"
    );
}
