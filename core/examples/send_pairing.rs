//! Puts a pairing file into an app over USB, the way Send to Apps does.
//!
//!   cargo run --release --example send_pairing -- <UDID> <bundle id> <pairing file> <path> [--remove <path>]...
use idevice::IdeviceService;
use idevice::house_arrest::HouseArrestClient;
use idevice::usbmuxd::{UsbmuxdAddr, UsbmuxdConnection};

#[tokio::main]
async fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let (udid, bundle, file, path) = (&args[0], &args[1], &args[2], &args[3]);
    let remove: Vec<String> = args[4..].chunks(2).filter(|c| c[0] == "--remove").map(|c| c[1].clone()).collect();
    let bytes = std::fs::read(file).unwrap();
    let mut mux = UsbmuxdConnection::default().await.unwrap();
    let device = mux.get_device(udid).await.unwrap();
    let provider = device.to_provider(UsbmuxdAddr::from_env_var().unwrap(), "send_pairing");
    let connect = || async { HouseArrestClient::connect(&provider).await.map_err(|e| e.to_string()) };
    match signer_core::app_files::put_in_documents(connect, bundle, &[(path.clone(), bytes)], &remove).await {
        Ok(()) => println!("{bundle}: wrote {path}, removed {remove:?}"),
        Err(e) => println!("{bundle}: {e}"),
    }
}
