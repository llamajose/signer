//! Times Signer's install paths against a device over USB.
//!
//!   cargo run --release --example install_bench -- pack <dir with Payload/> <out dir>
//!   cargo run --release --example install_bench -- dir  <UDID> <path/To.app>
//!   cargo run --release --example install_bench -- ipa  <UDID> <path/To.ipa>
use std::path::Path;
use std::time::Instant;

use idevice::usbmuxd::{UsbmuxdAddr, UsbmuxdConnection};

#[tokio::main]
async fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    match args.first().map(String::as_str) {
        Some("pack") => {
            let root = Path::new(&args[1]);
            let threads = std::thread::available_parallelism().map(|n| n.get()).unwrap_or(1).min(8);
            for (label, level, t) in [("stored", None, 1), ("deflate6-1t", Some(6), 1), ("deflate1-1t", Some(1), 1),
                                      ("deflate6-mt", Some(6), threads), ("deflate1-mt", Some(1), threads)] {
                let out = Path::new(&args[2]).join(format!("{label}.ipa"));
                let start = Instant::now();
                signer_core::ipa_install_bench::package(root, &out, level, t).unwrap();
                let size = std::fs::metadata(&out).unwrap().len();
                println!("package {label}: {:.2}s, {} MB", start.elapsed().as_secs_f64(), size / 1_000_000);
            }
        }
        Some(mode @ ("dir" | "ipa")) => {
            let (udid, path) = (&args[1], Path::new(&args[2]));
            let mut mux = UsbmuxdConnection::default().await.unwrap();
            let device = mux.get_device(udid).await.unwrap();
            let provider = device.to_provider(UsbmuxdAddr::from_env_var().unwrap(), "install_bench");
            let start = Instant::now();
            if mode == "dir" {
                isideload::sideload::install::install_app(&provider, path, |_| {}).await.unwrap();
                println!("dir install: {:.2}s total", start.elapsed().as_secs_f64());
            } else {
                let times = signer_core::ipa_install::install_ipa(&provider, path, |_| {}).await.unwrap();
                println!("ipa install: upload {:.2}s, install {:.2}s, {:.2}s total",
                         times.upload.as_secs_f64(), times.install.as_secs_f64(), start.elapsed().as_secs_f64());
            }
        }
        _ => eprintln!("usage: install_bench pack <dir> | dir <udid> <app> | ipa <udid> <ipa>"),
    }
}
