//! Making a pairing file on the iPhone itself (iOS 27+).
//!
//! iOS 27 lets the device start pairing with a computer: the computer
//! advertises `_remotepairing-pairable-host._tcp` over Bonjour, the user taps
//! "Pair with …" in Settings › Privacy & Security › Developer Mode and types a
//! 6-digit code the computer shows. Signer plays the computer: Rust listens and
//! runs the pairing (idevice's PairableHost), Swift advertises the service with
//! NetService and shows the code. The result is a RemotePairing file.

use std::net::Ipv4Addr;
use std::sync::Arc;
use std::time::Duration;

use idevice::remote_pairing::{PairableHost, PairableHostInfo, RpPairingFile, RpPairingSocket};
use tokio::net::TcpListener;
use tokio::sync::Notify;

use crate::portal::{join, spawn};
use crate::CoreError;

pub(crate) const SERVICE_TYPE: &str = "_remotepairing-pairable-host._tcp";
const HOST_NAME: &str = "Signer";
const TIMEOUT: Duration = Duration::from_secs(15 * 60);

static CANCEL: std::sync::LazyLock<Notify> = std::sync::LazyLock::new(Notify::new);

#[derive(Debug, Clone, uniffi::Record)]
pub struct TxtEntry {
    pub key: String,
    pub value: String,
}

/// Swift side of a pairing session.
#[uniffi::export(with_foreign)]
pub trait PairingHostListener: Send + Sync {
    /// Advertise `service_type` named `identifier` on `port` with these TXT records.
    fn advertise(&self, service_type: String, identifier: String, port: u16, txt: Vec<TxtEntry>);
    /// The iPhone connected; pairing has started.
    fn connected(&self);
    /// Show this code; the user types it into Settings.
    fn show_code(&self, code: String);
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct HostedPairing {
    /// RemotePairing file (plist), ready to save as Signer's pairing file.
    pub pairing_file: Vec<u8>,
    pub device_name: String,
    pub device_model: String,
}

/// Waits for this iPhone to pair with Signer. Returns the pairing file.
#[uniffi::export]
pub async fn host_device_pairing(listener: Arc<dyn PairingHostListener>) -> Result<HostedPairing, CoreError> {
    join(spawn(async move {
        tokio::select! {
            result = run(listener) => result,
            _ = CANCEL.notified() => Err(CoreError::Cancelled),
            _ = tokio::time::sleep(TIMEOUT) => Err(CoreError::internal("Pairing timed out. Start again when you're ready.")),
        }
    })?)
    .await
}

/// Stops a pairing session started with `host_device_pairing`.
#[uniffi::export]
pub fn cancel_device_pairing() {
    CANCEL.notify_waiters();
}

async fn run(listener: Arc<dyn PairingHostListener>) -> Result<HostedPairing, CoreError> {
    let tcp = TcpListener::bind((Ipv4Addr::UNSPECIFIED, 0))
        .await
        .map_err(|e| CoreError::internal(format!("Couldn't open a port for pairing: {e}")))?;
    let port = tcp.local_addr().map_err(CoreError::internal)?.port();

    let mut pairing_file = RpPairingFile::generate(HOST_NAME);
    let host_info = PairableHostInfo::generate(HOST_NAME, "Mac17,7");
    let identifier = pairing_file.identifier.clone();
    let txt = host_info
        .mdns_txt_records(&identifier)
        .into_iter()
        .map(|(key, value)| TxtEntry { key, value })
        .collect();
    listener.advertise(SERVICE_TYPE.to_string(), identifier.clone(), port, txt);
    tracing::info!("Waiting for this iPhone to pair (port {port})");

    loop {
        let (stream, from) = tcp.accept().await.map_err(CoreError::internal)?;
        tracing::info!("Pairing connection from {from}");
        listener.connected();
        let mut host = PairableHost::new(RpPairingSocket::new_device(stream), host_info.clone());
        let show = listener.clone();
        match host
            .accept(&mut pairing_file, |code| async move {
                show.show_code(code);
            })
            .await
        {
            Ok(peer) => {
                tracing::info!("Paired with {} ({})", peer.name, peer.model);
                return Ok(HostedPairing {
                    pairing_file: pairing_file.to_bytes(),
                    device_name: peer.name,
                    device_model: peer.model,
                });
            }
            // A wrong code or the user backing out: keep waiting for another try.
            Err(e) => tracing::warn!("Pairing attempt failed: {e}"),
        }
    }
}
