//! Talking to this iPhone through LocalDevVPN.
//!
//! LocalDevVPN loops traffic for 10.7.0.1 back to the device itself, so the app
//! can reach its own lockdownd and remote-pairing services:
//!
//! * Lockdown pairing file (iloader, idevice_pair): TCP to 10.7.0.1:62078,
//!   the way SideStore installs.
//! * RemotePairing file (StikDebug/Madeira JIT, iOS 17.4+): TCP to
//!   10.7.0.1:49152, pair-verify, TLS-PSK tunnel with a userspace TCP stack,
//!   then RSD, the way Xcode and StikJIT reach iOS 17+ services.
//!
//! iloader's iOS 17.4+ files contain both; lockdown is tried first.

use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::sync::Arc;
use std::time::Duration;

use idevice::RsdService;
use idevice::lockdown::LockdownClient;
use idevice::pairing_file::PairingFile;
use idevice::provider::TcpProvider;
use idevice::remote_pairing::{RemotePairingClient, RpPairingFile, RpPairingSocket, connect_tls_psk_tunnel_native};
use idevice::rsd::RsdHandshake;
use idevice::tcp::handle::AdapterHandle;
use isideload::util::device::IdeviceInfo;
use plist::Value;

use crate::portal::{join, spawn};
use crate::signing::SignProgress;
use crate::{CoreError, core};

const DEVICE_IP: Ipv4Addr = Ipv4Addr::new(10, 7, 0, 1);
const REMOTE_PAIRING_PORT: u16 = 49152;
const TIMEOUT: Duration = Duration::from_secs(12);
const HOST_NAME: &str = "Signer";

// ---------- types shared with Swift ----------

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum PairingKind {
    /// Lockdown pairing record only.
    Lockdown,
    /// RemotePairing (JIT) keys only; UDID comes from the device on connect.
    RemotePairing,
    /// iloader's iOS 17.4+ export: both.
    Combined,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct DeviceInfo {
    pub udid: String,
    pub name: Option<String>,
    pub ios_version: Option<String>,
    /// "lockdown loopback" or "RemotePairing tunnel".
    pub transport: String,
}

// ---------- pairing file parsing ----------

#[derive(Debug)]
pub(crate) struct ParsedPairing {
    pub(crate) kind: PairingKind,
    pub(crate) udid: Option<String>,
}

pub(crate) fn classify(bytes: &[u8]) -> Result<ParsedPairing, CoreError> {
    let value = Value::from_reader(std::io::Cursor::new(bytes))
        .map_err(|_| CoreError::internal("That file isn't a pairing file (it isn't a property list)."))?;
    let dict = value.as_dictionary().ok_or_else(|| CoreError::internal("That file isn't a pairing file."))?;
    let has = |k: &str| dict.contains_key(k);
    let lockdown = has("HostID") && has("DeviceCertificate");
    let remote = has("public_key") && has("private_key") && has("identifier");
    let kind = match (lockdown, remote) {
        (true, true) => PairingKind::Combined,
        (true, false) => PairingKind::Lockdown,
        (false, true) => PairingKind::RemotePairing,
        (false, false) => {
            let mut keys: Vec<&str> = dict.keys().map(String::as_str).collect();
            keys.sort_unstable();
            keys.truncate(12);
            return Err(CoreError::internal(format!(
                "That file isn't a pairing file. Keys found: {}",
                if keys.is_empty() { "none".into() } else { keys.join(", ") }
            )));
        }
    };
    let udid = dict
        .get("UDID")
        .and_then(Value::as_string)
        .filter(|u| !u.is_empty())
        .map(str::to_string);
    Ok(ParsedPairing { kind, udid })
}

// ---------- connections ----------

enum Connection {
    Lockdown(TcpProvider),
    Tunnel { adapter: AdapterHandle, handshake: RsdHandshake },
}

fn unreachable_error(detail: impl std::fmt::Display) -> CoreError {
    tracing::warn!("Device unreachable: {detail}");
    CoreError::internal(
        "Can't reach this device. Turn on your connection (Settings tab › Connection: LocalDevVPN, the WireGuard loopback or a proxy app), make sure you're on Wi-Fi, then try again.",
    )
}

async fn with_timeout<T, E: std::fmt::Display>(
    what: &str,
    fut: impl Future<Output = Result<T, E>>,
) -> Result<T, CoreError> {
    match tokio::time::timeout(TIMEOUT, fut).await {
        Ok(Ok(v)) => Ok(v),
        Ok(Err(e)) => Err(CoreError::internal(format!("{what}: {e}"))),
        Err(_) => Err(unreachable_error(format!("{what} timed out"))),
    }
}

async fn connect_lockdown(bytes: &[u8]) -> Result<(Connection, DeviceInfo), CoreError> {
    let pairing = PairingFile::from_bytes(bytes)
        .map_err(|e| CoreError::internal(format!("Pairing file can't be read: {e}")))?;
    let provider = TcpProvider {
        addr: IpAddr::V4(DEVICE_IP),
        scope_id: None,
        pairing_file: pairing,
        label: HOST_NAME.to_string(),
    };
    let info = match tokio::time::timeout(TIMEOUT, IdeviceInfo::from_device(&provider)).await {
        Ok(Ok(info)) => info,
        Ok(Err(e)) => {
            let text = e.to_string();
            tracing::warn!("Lockdown connection failed: {text}");
            if text.contains("onnection refused") || text.contains("unreachable") || text.contains("timed out") {
                return Err(unreachable_error(text));
            }
            return Err(CoreError::internal(
                "This iPhone rejected the pairing file. Export a fresh one from iloader and import it again.",
            ));
        }
        Err(_) => return Err(unreachable_error("lockdown timed out")),
    };
    Ok((
        Connection::Lockdown(provider),
        DeviceInfo { udid: info.udid, name: Some(info.name), ios_version: None, transport: "lockdown loopback".into() },
    ))
}

async fn connect_tunnel(bytes: &[u8]) -> Result<(Connection, DeviceInfo), CoreError> {
    let mut pairing = RpPairingFile::from_bytes(bytes)
        .map_err(|e| CoreError::internal(format!("RemotePairing file can't be read: {e}")))?;
    let addr = SocketAddr::new(IpAddr::V4(DEVICE_IP), REMOTE_PAIRING_PORT);

    let stream = match tokio::time::timeout(TIMEOUT, tokio::net::TcpStream::connect(addr)).await {
        Ok(Ok(s)) => s,
        Ok(Err(e)) => return Err(unreachable_error(e)),
        Err(_) => return Err(unreachable_error("remote pairing connect timed out")),
    };
    let mut client = RemotePairingClient::new(RpPairingSocket::new(stream), HOST_NAME);
    // A valid pairing file never needs a PIN; asking for one means the device
    // forgot this pairing.
    let verified = tokio::time::timeout(TIMEOUT, client.connect(&mut pairing, async || String::new())).await;
    match verified {
        Ok(Ok(())) => {}
        Ok(Err(e)) => {
            tracing::warn!("Pair-verify failed: {e}");
            return Err(CoreError::internal(
                "This iPhone no longer accepts that RemotePairing file. Pair again in StikDebug/Madeira (or use iloader's file) and import it again.",
            ));
        }
        Err(_) => return Err(unreachable_error("pair-verify timed out")),
    }

    let tunnel_port = with_timeout("Opening tunnel", client.create_tcp_listener()).await?;
    let tunnel_stream =
        with_timeout("Connecting tunnel", tokio::net::TcpStream::connect(SocketAddr::new(addr.ip(), tunnel_port))).await?;
    let tunnel =
        with_timeout("Securing tunnel", connect_tls_psk_tunnel_native(tunnel_stream, client.encryption_key())).await?;

    let client_ip: IpAddr = tunnel.info.client_address.parse().map_err(CoreError::internal)?;
    let server_ip: IpAddr = tunnel.info.server_address.parse().map_err(CoreError::internal)?;
    let mtu = tunnel.info.mtu as usize;
    let rsd_port = tunnel.info.server_rsd_port;

    let mut adapter = idevice::tcp::adapter::Adapter::new(Box::new(tunnel.into_inner()), client_ip, server_ip);
    adapter.set_mss(mtu.min(8192) - 60);
    let mut adapter = adapter.to_async_handle();
    let rsd_stream = with_timeout("Reaching RSD", adapter.connect(rsd_port)).await?;
    let mut handshake = with_timeout("RSD handshake", RsdHandshake::new(rsd_stream)).await?;

    // The handshake has no device name; lockdown over the trusted tunnel does.
    let name = match tokio::time::timeout(
        Duration::from_secs(5),
        <LockdownClient as RsdService>::connect_rsd(&mut adapter, &mut handshake),
    )
    .await
    {
        Ok(Ok(mut lockdown)) => lockdown
            .get_value(Some("DeviceName"), None)
            .await
            .ok()
            .and_then(|v| v.as_string().map(str::to_string)),
        _ => None,
    };
    let prop = |k: &str| handshake.properties.get(k).and_then(Value::as_string).map(str::to_string);
    let udid = prop("UniqueDeviceID")
        .ok_or_else(|| CoreError::internal("The device didn't report its UDID over the tunnel."))?;
    let info = DeviceInfo {
        udid,
        name: name.or_else(|| prop("DeviceName")),
        ios_version: prop("OSVersion").or_else(|| prop("ProductVersion")),
        transport: "RemotePairing tunnel".into(),
    };
    Ok((Connection::Tunnel { adapter, handshake }, info))
}

async fn connect(bytes: &[u8]) -> Result<(Connection, DeviceInfo), CoreError> {
    match classify(bytes)?.kind {
        PairingKind::Lockdown => connect_lockdown(bytes).await,
        PairingKind::RemotePairing => connect_tunnel(bytes).await,
        PairingKind::Combined => match connect_lockdown(bytes).await {
            Ok(c) => Ok(c),
            Err(e) => {
                tracing::info!("Lockdown failed ({e}); trying the RemotePairing tunnel");
                connect_tunnel(bytes).await
            }
        },
    }
}

fn read_pairing(path: &str) -> Result<Vec<u8>, CoreError> {
    std::fs::read(path).map_err(|_| CoreError::internal("Import a pairing file on the Settings tab first."))
}

// ---------- exported API ----------

/// Connects through LocalDevVPN and reports who answered. Also how a
/// RemotePairing-only file learns this device's UDID.
#[uniffi::export]
pub async fn check_device(pairing_path: String) -> Result<DeviceInfo, CoreError> {
    join(spawn(async move {
        let bytes = read_pairing(&pairing_path)?;
        let (_connection, info) = connect(&bytes).await?;
        tracing::info!("Reached {} ({}) via {}", info.name.as_deref().unwrap_or("device"), info.udid, info.transport);
        Ok(info)
    })?)
    .await
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct InstalledApp {
    pub bundle_id: String,
    pub name: String,
    pub version: Option<String>,
    /// `TEAMID.<app id>` from the app's entitlements, if it has one.
    pub app_identifier: Option<String>,
    /// Signed by a developer (sideloaded), not the App Store or Apple.
    pub sideloaded: bool,
}

/// Apps installed on this device (user apps only), for matching bundle IDs.
#[uniffi::export]
pub async fn list_installed_apps(pairing_path: String) -> Result<Vec<InstalledApp>, CoreError> {
    use idevice::IdeviceService;
    use idevice::installation_proxy::InstallationProxyClient;
    join(spawn(async move {
        let bytes = read_pairing(&pairing_path)?;
        let (connection, _) = connect(&bytes).await?;
        let apps = match connection {
            Connection::Lockdown(provider) => {
                let mut client = with_timeout("installation proxy", InstallationProxyClient::connect(&provider)).await?;
                with_timeout("app list", client.get_apps(Some("User"), None)).await?
            }
            Connection::Tunnel { mut adapter, mut handshake } => {
                let mut client =
                    with_timeout("installation proxy", InstallationProxyClient::connect_rsd(&mut adapter, &mut handshake)).await?;
                with_timeout("app list", client.get_apps(Some("User"), None)).await?
            }
        };
        let mut list: Vec<InstalledApp> = apps
            .into_iter()
            .filter_map(|(bundle_id, value)| {
                let dict = value.into_dictionary()?;
                let text = |k: &str| dict.get(k).and_then(Value::as_string).map(str::to_string);
                let signer = text("SignerIdentity").unwrap_or_default();
                let app_identifier = dict
                    .get("Entitlements")
                    .and_then(Value::as_dictionary)
                    .and_then(|e| e.get("application-identifier"))
                    .and_then(Value::as_string)
                    .map(str::to_string);
                Some(InstalledApp {
                    name: text("CFBundleDisplayName").or_else(|| text("CFBundleName")).unwrap_or_else(|| bundle_id.clone()),
                    version: text("CFBundleShortVersionString"),
                    sideloaded: !signer.is_empty() && !signer.contains("Apple iPhone OS Application Signing"),
                    app_identifier,
                    bundle_id,
                })
            })
            .collect();
        list.sort_by(|a, b| b.sideloaded.cmp(&a.sideloaded).then(a.name.to_lowercase().cmp(&b.name.to_lowercase())));
        Ok(list)
    })?)
    .await
}

/// Installs a signed app onto this device: uploads `apps/<id>/signed.ipa` as
/// one file for installd to unzip, or the unpacked `Payload/<app_dir_name>`
/// file by file for apps signed before signed.ipa existed.
#[uniffi::export]
pub async fn install_signed_app(
    id: String,
    app_dir_name: String,
    pairing_path: String,
    progress: Arc<dyn SignProgress>,
) -> Result<DeviceInfo, CoreError> {
    join(spawn(async move {
        let app_root = core()?.storage_dir.join("apps").join(&id);
        let ipa = app_root.join("signed.ipa");
        let app_dir = if ipa.is_file() {
            None
        } else {
            let (root, name) = (app_root.clone(), app_dir_name.clone());
            Some(crate::signing::blocking(move || crate::signing::unpacked_app(&root, &name)).await?)
        };
        let started = std::time::Instant::now();
        let bytes = read_pairing(&pairing_path)?;
        progress.update(0.0, "Connecting".into());
        let (connection, info) = connect(&bytes).await?;
        tracing::info!("Installing {app_dir_name} via {}", info.transport);

        let cb_progress = progress.clone();
        let report = move |pct: u64| {
            let stage = if pct < 70 { "Uploading" } else { "Installing" };
            cb_progress.update((pct as f32 / 100.0).min(1.0), stage.into());
        };
        let result: Result<String, String> = match (connection, &app_dir) {
            (Connection::Lockdown(provider), None) => crate::ipa_install::install_ipa(&provider, &ipa, report)
                .await
                .map(|t| format!("upload {:.1}s, install {:.1}s", t.upload.as_secs_f64(), t.install.as_secs_f64())),
            (Connection::Tunnel { mut adapter, mut handshake }, None) => {
                crate::ipa_install::install_ipa_rsd(&mut adapter, &mut handshake, &ipa, report)
                    .await
                    .map(|t| format!("upload {:.1}s, install {:.1}s", t.upload.as_secs_f64(), t.install.as_secs_f64()))
            }
            (Connection::Lockdown(provider), Some(dir)) => isideload::sideload::install::install_app(&provider, dir, report)
                .await
                .map(|()| "unpacked folder".into())
                .map_err(|e| e.to_string()),
            (Connection::Tunnel { mut adapter, mut handshake }, Some(dir)) => {
                isideload::sideload::install::install_app_rsd(&mut adapter, &mut handshake, dir, report)
                    .await
                    .map(|()| "unpacked folder".into())
                    .map_err(|e| e.to_string())
            }
        };
        let detail = result.map_err(|full| {
            tracing::error!("{}", full.trim());
            CoreError::Internal { message: install_message(&full) }
        })?;
        progress.update(1.0, "Installed".into());
        tracing::info!("Installed {app_dir_name} in {:.1}s ({detail})", started.elapsed().as_secs_f64());
        // signed.ipa can recreate it; the unpacked copy was most of the app's disk use.
        let root = app_root.clone();
        let _ = crate::signing::blocking(move || Ok(crate::signing::discard_unpacked(&root))).await;
        Ok(info)
    })?)
    .await
}

/// Copies this device's pairing file into another app's Documents folder at
/// each of `paths` (SideStore, StikDebug and others read it from there), after
/// deleting `remove_paths` (older copies the app would read first).
#[uniffi::export]
pub async fn send_pairing_file(
    pairing_path: String,
    bundle_id: String,
    paths: Vec<String>,
    remove_paths: Vec<String>,
) -> Result<(), CoreError> {
    join(spawn(async move {
        use idevice::IdeviceService as _;
        let bytes = read_pairing(&pairing_path)?;
        let (connection, _) = connect(&bytes).await?;
        let files: Vec<(String, Vec<u8>)> = paths.into_iter().map(|p| (p, bytes.clone())).collect();
        let failed = |e: idevice::IdeviceError| format!("Couldn't reach the app file service: {e}");
        let result = match connection {
            Connection::Lockdown(provider) => {
                let connect = || async { idevice::house_arrest::HouseArrestClient::connect(&provider).await.map_err(failed) };
                crate::app_files::put_in_documents(connect, &bundle_id, &files, &remove_paths).await
            }
            Connection::Tunnel { adapter, handshake } => {
                let shared = tokio::sync::Mutex::new((adapter, handshake));
                let connect = || async {
                    let mut guard = shared.lock().await;
                    let (adapter, handshake) = &mut *guard;
                    idevice::house_arrest::HouseArrestClient::connect_rsd(adapter, handshake).await.map_err(failed)
                };
                crate::app_files::put_in_documents(connect, &bundle_id, &files, &remove_paths).await
            }
        };
        result.map_err(CoreError::internal)?;
        tracing::info!("Sent the pairing file to {bundle_id}");
        Ok(())
    })?)
    .await
}

/// Turns installd's error text into something actionable.
fn install_message(full: &str) -> String {
    let lower = full.to_lowercase();
    if lower.contains("applicationverificationfailed") || lower.contains("verification") {
        "iOS rejected the app's signature. Make sure Developer Mode is on (Settings > Privacy & Security), then sign the app again.".into()
    } else if lower.contains("maximum number of installed apps") || lower.contains("3 active") {
        "Free Apple IDs can only have 3 sideloaded apps installed at once. Delete one and try again.".into()
    } else if lower.contains("devicefamily") || lower.contains("minimum") {
        "This app doesn't support this iPhone or iOS version.".into()
    } else {
        crate::root_cause_of(full)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn plist_bytes(entries: &[(&str, Value)]) -> Vec<u8> {
        let mut dict = plist::Dictionary::new();
        for (k, v) in entries {
            dict.insert(k.to_string(), v.clone());
        }
        let mut out = Vec::new();
        Value::Dictionary(dict).to_writer_xml(&mut out).unwrap();
        out
    }

    #[test]
    fn classifies_formats() {
        let lockdown = plist_bytes(&[
            ("HostID", "H".into()),
            ("DeviceCertificate", Value::Data(vec![1])),
            ("UDID", "U1".into()),
        ]);
        let p = classify(&lockdown).unwrap();
        assert_eq!(p.kind, PairingKind::Lockdown);
        assert_eq!(p.udid.as_deref(), Some("U1"));

        let rp = plist_bytes(&[
            ("public_key", Value::Data(vec![0; 32])),
            ("private_key", Value::Data(vec![0; 32])),
            ("identifier", "madeira".into()),
        ]);
        let p = classify(&rp).unwrap();
        assert_eq!(p.kind, PairingKind::RemotePairing);
        assert!(p.udid.is_none());

        let combined = plist_bytes(&[
            ("HostID", "H".into()),
            ("DeviceCertificate", Value::Data(vec![1])),
            ("public_key", Value::Data(vec![0; 32])),
            ("private_key", Value::Data(vec![0; 32])),
            ("identifier", "iloader-x".into()),
        ]);
        assert_eq!(classify(&combined).unwrap().kind, PairingKind::Combined);

        let junk = plist_bytes(&[("Foo", "bar".into())]);
        assert!(classify(&junk).unwrap_err().to_string().contains("Foo"));
        assert!(classify(b"nope").is_err());
    }

    #[test]
    fn install_messages() {
        assert!(install_message("ApplicationVerificationFailed").contains("Developer Mode"));
        assert!(install_message("● x\n ● Some root problem\n").contains("Some root problem"));
    }

    #[tokio::test]
    async fn missing_pairing_file_is_explained() {
        let err = read_pairing("/nonexistent/pairing.plist").unwrap_err().to_string();
        assert!(err.contains("Import a pairing file"));
    }
}
