//! Installs a signed app by uploading its `signed.ipa` as one file and letting
//! installd unzip it. Uploading the unpacked bundle sends every file through
//! AFC separately (open, write, close each), which is slow for apps with
//! thousands of files.

use std::fs::File;
use std::io::Read;
use std::path::Path;
use std::time::{Duration, Instant};

use idevice::afc::AfcClient;
use idevice::afc::opcode::AfcFopenMode;
use idevice::installation_proxy::InstallationProxyClient;
use idevice::provider::{IdeviceProvider, RsdProvider};
use idevice::rsd::RsdHandshake;
use idevice::{IdeviceError, IdeviceService, RsdService};

const CHUNK: usize = 4 * 1024 * 1024;

/// How long each part of an install took.
#[derive(Debug, Default, Clone, Copy)]
pub struct InstallTimes {
    pub upload: Duration,
    pub install: Duration,
}

/// Over a lockdown connection (pairing file + loopback).
pub async fn install_ipa(
    provider: &impl IdeviceProvider,
    ipa: &Path,
    progress: impl Fn(u64) + Send + Sync,
) -> Result<InstallTimes, String> {
    let mut afc = AfcClient::connect(provider).await.map_err(err)?;
    let dest = staging_path(ipa);
    let start = Instant::now();
    upload(&mut afc, ipa, &dest, &progress).await?;
    let upload_time = start.elapsed();
    let mut proxy = InstallationProxyClient::connect(provider).await.map_err(err)?;
    let start = Instant::now();
    let result = run_install(&mut proxy, &dest, &progress).await;
    let _ = afc.remove(dest).await;
    result?;
    Ok(InstallTimes { upload: upload_time, install: start.elapsed() })
}

/// Over a RemotePairing tunnel.
pub async fn install_ipa_rsd(
    provider: &mut impl RsdProvider,
    handshake: &mut RsdHandshake,
    ipa: &Path,
    progress: impl Fn(u64) + Send + Sync,
) -> Result<InstallTimes, String> {
    let mut afc = AfcClient::connect_rsd(provider, handshake).await.map_err(err)?;
    let dest = staging_path(ipa);
    let start = Instant::now();
    upload(&mut afc, ipa, &dest, &progress).await?;
    let upload_time = start.elapsed();
    let mut proxy = InstallationProxyClient::connect_rsd(provider, handshake).await.map_err(err)?;
    let start = Instant::now();
    let result = run_install(&mut proxy, &dest, &progress).await;
    let _ = afc.remove(dest).await;
    result?;
    Ok(InstallTimes { upload: upload_time, install: start.elapsed() })
}

fn staging_path(ipa: &Path) -> String {
    let stem = ipa.parent().and_then(|p| p.file_name()).map(|n| n.to_string_lossy().to_string());
    format!("PublicStaging/signer-{}.ipa", stem.unwrap_or_else(|| "app".into()))
}

fn err(e: IdeviceError) -> String {
    e.to_string()
}

async fn upload(
    afc: &mut AfcClient,
    ipa: &Path,
    dest: &str,
    progress: &(dyn Fn(u64) + Send + Sync),
) -> Result<(), String> {
    let _ = afc.mk_dir("PublicStaging").await; // usually exists already
    let total = std::fs::metadata(ipa).map_err(|e| e.to_string())?.len().max(1);
    let mut file = File::open(ipa).map_err(|e| e.to_string())?;
    let mut handle = afc.open(dest, AfcFopenMode::WrOnly).await.map_err(err)?;
    let mut buffer = vec![0u8; CHUNK];
    let mut sent = 0u64;
    loop {
        let n = file.read(&mut buffer).map_err(|e| e.to_string())?;
        if n == 0 {
            break;
        }
        handle.write_entire(&buffer[..n]).await.map_err(err)?;
        sent += n as u64;
        progress(sent * 70 / total);
    }
    handle.close().await.map_err(err)?;
    Ok(())
}

async fn run_install(
    proxy: &mut InstallationProxyClient,
    dest: &str,
    progress: &(dyn Fn(u64) + Send + Sync),
) -> Result<(), String> {
    proxy
        .install_with_callback(
            dest.to_string(),
            Some(plist::Value::Dictionary(plist::Dictionary::new())),
            async |(percentage, _)| progress(70 + percentage * 30 / 100),
            (),
        )
        .await
        .map_err(err)
}
