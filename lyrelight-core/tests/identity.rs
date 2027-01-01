use lyrelight_core::{bundle_id_prefix, product_name};

#[test]
fn product_name_is_lyrelight() {
    assert_eq!(product_name(), "Lyrelight");
}

#[test]
fn bundle_id_prefix_is_app_lyrelight() {
    assert_eq!(bundle_id_prefix(), "app.lyrelight");
}

#[test]
fn macos_app_bundle_id_uses_the_prefix() {
    let bundle_id = format!("{}.Lyrelight", bundle_id_prefix());
    assert_eq!(bundle_id, "app.lyrelight.Lyrelight");
    assert!(bundle_id.starts_with("app.lyrelight."));
}
