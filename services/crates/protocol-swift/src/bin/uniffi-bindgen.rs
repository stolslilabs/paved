//! UniFFI's generator, as scripts/services/swift-bindings.sh runs it (`cargo run --features cli --bin uniffi-bindgen`).

fn main() {
    uniffi::uniffi_bindgen_main()
}
