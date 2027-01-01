//! C ABI surface. The Core Audio IOProc stays on this path in later slices;
//! PCM never crosses UniFFI.

/// ABI version for the C surface. Increment when the C layout changes.
pub const LYRELIGHT_C_ABI_VERSION: u32 = 1;

/// C ABI version, callable from C and from the Swift bridging header.
#[no_mangle]
pub extern "C" fn lyrelight_c_abi_version() -> u32 {
    LYRELIGHT_C_ABI_VERSION
}
