use lyrelight_ffi::{bundle_id_prefix, product_name};

#[test]
fn ffi_exposes_core_product_name() {
    assert_eq!(product_name(), "Lyrelight");
}

#[test]
fn ffi_exposes_core_bundle_id_prefix() {
    assert_eq!(bundle_id_prefix(), "app.lyrelight");
}
