//! Lists or reads an app's Documents over USB:
//!   list_documents <UDID> <bundle id> [path to list or read, relative to Documents]
use idevice::IdeviceService;
use idevice::afc::opcode::AfcFopenMode;
use idevice::house_arrest::HouseArrestClient;
use idevice::usbmuxd::{UsbmuxdAddr, UsbmuxdConnection};

#[tokio::main]
async fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let mut mux = UsbmuxdConnection::default().await.unwrap();
    let device = mux.get_device(&args[0]).await.unwrap();
    let provider = device.to_provider(UsbmuxdAddr::from_env_var().unwrap(), "list_documents");
    let mut afc = HouseArrestClient::connect(&provider).await.unwrap().vend_documents(args[1].clone()).await.unwrap();
    let path = format!("/Documents/{}", args.get(2).map(String::as_str).unwrap_or(""));
    match afc.list_dir(path.clone()).await {
        Ok(list) => println!("{list:?}"),
        Err(_) => {
            let mut file = afc.open(path, AfcFopenMode::RdOnly).await.unwrap();
            let bytes = file.read_entire().await.unwrap();
            println!("{}", String::from_utf8_lossy(&bytes));
        }
    }
}
