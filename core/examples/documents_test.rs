//! Checks writing into other apps' Documents over USB, without touching their
//! real files: writes a test file, reads it back, deletes it.
//!
//!   cargo run --release --example documents_test -- <UDID> <bundle id>...
use idevice::IdeviceService;
use idevice::afc::opcode::AfcFopenMode;
use idevice::house_arrest::HouseArrestClient;
use idevice::usbmuxd::{UsbmuxdAddr, UsbmuxdConnection};

#[tokio::main]
async fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let mut mux = UsbmuxdConnection::default().await.unwrap();
    let device = mux.get_device(&args[0]).await.unwrap();
    let provider = device.to_provider(UsbmuxdAddr::from_env_var().unwrap(), "documents_test");
    for bundle in &args[1..] {
        let payload = format!("signer test {bundle}").into_bytes();
        let path = "SignerTest/check.txt".to_string();
        let connect = || async { HouseArrestClient::connect(&provider).await.map_err(|e| e.to_string()) };
        match signer_core::app_files::put_in_documents(connect, bundle, &[(path.clone(), payload.clone())], &[]).await {
            Err(e) => println!("{bundle}: write failed: {e}"),
            Ok(()) => {
                let house = HouseArrestClient::connect(&provider).await.unwrap();
                let mut afc = match house.vend_documents(bundle.clone()).await {
                    Ok(afc) => afc,
                    Err(_) => HouseArrestClient::connect(&provider).await.unwrap().vend_container(bundle.clone()).await.unwrap(),
                };
                let mut file = afc.open(format!("/Documents/{path}"), AfcFopenMode::RdOnly).await.unwrap();
                let back = file.read_entire().await.unwrap();
                file.close().await.unwrap();
                let _ = afc.remove_all("/Documents/SignerTest").await;
                println!("{bundle}: wrote and read back {} bytes, match={}", back.len(), back == payload);
            }
        }
    }
}
