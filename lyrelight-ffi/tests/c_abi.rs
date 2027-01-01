use lyrelight_ffi::lyrelight_c_abi_version;

#[test]
fn c_abi_version_is_one_on_this_scaffold() {
    assert_eq!(lyrelight_c_abi_version(), 1);
}
