//! Rust core for Signer.
//!
//! Wraps `isideload` (Apple ID auth, developer portal, signing, install) and
//! exposes a small API to Swift through UniFFI. Swift owns the UI; Rust owns
//! everything that talks to Apple or to the device.

use std::path::PathBuf;
use std::sync::{Arc, OnceLock};

use tokio::runtime::Runtime;
use tracing_subscriber::{filter::LevelFilter, layer::SubscriberExt, Layer};

mod auth;
mod certsign;
mod certstatus;
mod device;
mod devportal;
mod logging;
mod macho;
mod portal;
mod loopback;
mod pairing_host;
mod repos;
mod signing;
#[doc(hidden)]
pub mod ipa_install;
#[doc(hidden)]
pub mod app_files;
mod storage;
mod tweaks;

pub use auth::{
    AccountInfo, TeamInfo, TrustedPhone, TwoFactorAction, TwoFactorHandler, TwoFactorMethod,
    TwoFactorPrompt, current_account, default_anisette_url, sign_in, sign_out,
};
pub use pairing_host::{HostedPairing, PairingHostListener, TxtEntry, cancel_device_pairing, host_device_pairing};
pub use device::{InstalledApp, list_installed_apps};
pub use loopback::{ConnectionProbe, LoopbackStatus, loopback_config, loopback_status, probe_connection, start_loopback};
pub use repos::{RepoIndex, RepoPackage, download_repo_package, fetch_repo, tweak_targets};
pub use certsign::{CertificateSigning, ImportedCertificate, ProfileInfo, ProfileKind, read_mobileprovision, read_p12};
pub use certstatus::{CertificateState, CertificateStatus, apple_id_certificate_status, certificate_status};
pub use device::{DeviceInfo, PairingKind, check_device, install_signed_app, send_pairing_file};
pub use devportal::{
    PortalAppGroup, PortalAppId, PortalCertificateDetail, PortalDevice, PortalFeature, PortalProfile,
    PortalSnapshot, fetch_portal, portal_add_app_id, portal_add_device, portal_delete_app_id,
    portal_download_profile, portal_revoke_certificate,
};
pub use logging::{LogLevel, LogSink};
pub use portal::{
    AppIdUsage, CertificateInfo, CertificateLimitHandler, PairingInfo, PortalCertificate,
    SigningExport, app_id_usage, certificate_p12, ensure_certificate, export_signing_bundle, read_pairing_file,
    register_device,
};
pub use signing::{
    IconImage, IpaInfo, PlistEdit, PlistValue, SignOptions, SignProgress, SignedApp, inspect_ipa, refresh_app, sign_ipa,
};
pub use storage::SecureStore;

/// For examples/install_bench.rs only.
#[doc(hidden)]
pub mod ipa_install_bench {
    pub fn package(app_root: &std::path::Path, out: &std::path::Path, level: Option<i64>, threads: usize)
        -> Result<(), crate::CoreError> {
        crate::signing::package_ipa_with(app_root, out, level, threads)
    }
}

uniffi::setup_scaffolding!();

#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum CoreError {
    #[error("Signer core is already initialized")]
    AlreadyInitialized,
    #[error("Signer core is not initialized")]
    NotInitialized,
    #[error("Not signed in")]
    NotSignedIn,
    #[error("Cancelled")]
    Cancelled,
    /// Apple rejected the sign-in or a developer-portal request.
    #[error("{message}")]
    Auth { message: String },
    #[error("{message}")]
    Internal { message: String },
}

impl CoreError {
    fn internal(message: impl std::fmt::Display) -> Self {
        CoreError::Internal { message: message.to_string() }
    }

    /// Logs the full error chain; the message shown to the user is just the
    /// innermost cause (e.g. "Auth error -20970: Your account information was
    /// entered incorrectly.").
    pub(crate) fn auth(report: impl std::fmt::Display) -> Self {
        let full = report.to_string();
        tracing::error!("{}", full.trim());
        CoreError::Auth { message: root_cause(&full) }
    }
}

/// rootcause renders each context as a line starting with "●"; the last one
/// is the root cause. Falls back to the whole text.
pub(crate) fn root_cause_of(rendered: &str) -> String {
    root_cause(rendered)
}

fn root_cause(rendered: &str) -> String {
    rendered
        .lines()
        .filter_map(|line| line.trim_start().strip_prefix('●'))
        .map(str::trim)
        .filter(|line| !line.is_empty())
        .last()
        .map(str::to_string)
        .unwrap_or_else(|| rendered.trim().to_string())
}

#[cfg(test)]
mod tests {
    use super::root_cause;

    #[test]
    fn picks_innermost_cause() {
        let rendered = "● Failed to log in to Apple ID\n ├ src/a.rs:1\n │\n ● GrandSlam error\n ├ src/b.rs:2\n │\n ● Auth error -20970: Your account information was entered incorrectly.\n ╰ src/c.rs:3";
        assert_eq!(root_cause(rendered), "Auth error -20970: Your account information was entered incorrectly.");
    }

    #[test]
    fn falls_back_to_plain_text() {
        assert_eq!(root_cause("  plain error \n"), "plain error");
    }
}

/// Process-wide state. Created once by `init_core`.
pub(crate) struct Core {
    pub(crate) runtime: Runtime,
    pub(crate) storage_dir: PathBuf,
    pub(crate) secure_store: Arc<dyn SecureStore>,
}

static CORE: OnceLock<Core> = OnceLock::new();

pub(crate) fn core() -> Result<&'static Core, CoreError> {
    CORE.get().ok_or(CoreError::NotInitialized)
}

/// Version string shown in the app.
#[uniffi::export]
pub fn core_version() -> String {
    format!("signer-core {}", env!("CARGO_PKG_VERSION"))
}

/// Must be called once at app launch, before any other core call.
///
/// * `storage_dir` – writable directory inside the app container where the
///   core keeps anisette state, certificates and cached profiles.
/// * `log_sink` – receives every log line so the Logs tab can show it.
/// * `secure_store` – Keychain-backed store for anisette state and certificates.
#[uniffi::export]
pub fn init_core(
    storage_dir: String,
    log_sink: Arc<dyn LogSink>,
    secure_store: Arc<dyn SecureStore>,
) -> Result<(), CoreError> {
    if CORE.get().is_some() {
        return Err(CoreError::AlreadyInitialized);
    }

    // Logging first, so everything below is visible in the app.
    let layer = logging::SinkLayer::new(log_sink).with_filter(LevelFilter::INFO);
    let subscriber = tracing_subscriber::registry().with(layer);
    // Ignore the error if a subscriber is already set (e.g. in tests).
    let _ = tracing::subscriber::set_global_default(subscriber);

    // rustls needs a process-wide crypto provider; isideload uses ring.
    let _ = rustls::crypto::ring::default_provider().install_default();

    isideload::init().map_err(|e| CoreError::internal(format!("isideload init failed: {e}")))?;

    let storage_dir = PathBuf::from(storage_dir);
    std::fs::create_dir_all(&storage_dir)
        .map_err(|e| CoreError::internal(format!("cannot create storage dir {}: {e}", storage_dir.display())))?;

    let runtime = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .thread_name("signer-core")
        .enable_all()
        .build()
        .map_err(|e| CoreError::internal(format!("cannot start async runtime: {e}")))?;

    CORE.set(Core { runtime, storage_dir: storage_dir.clone(), secure_store })
        .map_err(|_| CoreError::AlreadyInitialized)?;

    tracing::info!("{} ready, storage at {}", core_version(), storage_dir.display());
    Ok(())
}
