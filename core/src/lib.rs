//! Rust core for Signer.
//!
//! Wraps `isideload` (Apple ID auth, developer portal, signing, install) and
//! exposes a small API to Swift through UniFFI. Swift owns the UI; Rust owns
//! everything that talks to Apple or to the device.

use std::path::PathBuf;
use std::sync::{Arc, OnceLock};

use tokio::runtime::Runtime;
use tracing_subscriber::{filter::LevelFilter, layer::SubscriberExt, Layer};

mod logging;

pub use logging::{LogLevel, LogSink};

uniffi::setup_scaffolding!();

#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum CoreError {
    #[error("Signer core is already initialized")]
    AlreadyInitialized,
    #[error("Signer core is not initialized")]
    NotInitialized,
    #[error("{message}")]
    Internal { message: String },
}

impl CoreError {
    fn internal(message: impl std::fmt::Display) -> Self {
        CoreError::Internal { message: message.to_string() }
    }
}

/// Process-wide state. Created once by `init_core`.
#[allow(dead_code)] // fields are used from step 2 onward (login, signing)
pub(crate) struct Core {
    pub(crate) runtime: Runtime,
    pub(crate) storage_dir: PathBuf,
}

static CORE: OnceLock<Core> = OnceLock::new();

#[allow(dead_code)]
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
#[uniffi::export]
pub fn init_core(storage_dir: String, log_sink: Arc<dyn LogSink>) -> Result<(), CoreError> {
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

    CORE.set(Core { runtime, storage_dir: storage_dir.clone() })
        .map_err(|_| CoreError::AlreadyInitialized)?;

    tracing::info!("{} ready, storage at {}", core_version(), storage_dir.display());
    Ok(())
}
