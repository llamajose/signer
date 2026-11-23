//! Prints what Signer reads from IPAs: cargo run -p signer-core --example inspect -- a.ipa b.ipa
fn main() {
    for path in std::env::args().skip(1) {
        match signer_core::inspect_ipa(path.clone()) {
            Ok(i) => println!(
                "{}: name={:?} id={} version={:?} minOS={:?} extensions={} size={}KB icon={} entitlements={:?}",
                path.rsplit('/').next().unwrap_or(&path), i.name, i.bundle_id, i.version, i.minimum_os,
                i.extension_count, i.size_bytes / 1024,
                i.icon_png.map(|b| format!("{} bytes", b.len())).unwrap_or_else(|| "none".into()),
                i.requested_entitlements
            ),
            Err(e) => println!("{path}: ERROR {e}"),
        }
    }
}
