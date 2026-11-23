//! Secret storage. Swift implements `SecureStore` on top of the Keychain;
//! Rust adapts it to isideload's `SideloadingStorage` (anisette state,
//! certificates and private keys all go through here).

use std::sync::Arc;

use isideload::util::storage::SideloadingStorage;
use rootcause::{Report, report};

/// Implemented in Swift (Keychain). Values are opaque strings; binary data
/// arrives base64-encoded.
#[uniffi::export(with_foreign)]
pub trait SecureStore: Send + Sync {
    fn get(&self, key: String) -> Option<String>;
    /// Returns false if the value could not be saved.
    fn set(&self, key: String, value: String) -> bool;
    fn remove(&self, key: String);
}

pub(crate) struct ForeignStorage(pub(crate) Arc<dyn SecureStore>);

impl SideloadingStorage for ForeignStorage {
    fn store(&self, key: &str, value: &str) -> Result<(), Report> {
        if self.0.set(key.to_string(), value.to_string()) {
            Ok(())
        } else {
            Err(report!("Keychain refused to save {key}"))
        }
    }

    fn retrieve(&self, key: &str) -> Result<Option<String>, Report> {
        Ok(self.0.get(key.to_string()).filter(|v| !v.is_empty()))
    }

    fn delete(&self, key: &str) -> Result<(), Report> {
        self.0.remove(key.to_string());
        Ok(())
    }
}

/// Anisette state kept per server. Servers can't use each other's
/// provisioning, so trying another server used to wipe the state Apple already
/// trusts for the usual one (and trigger 2FA on the way back). The default
/// server keeps the original, unprefixed keys.
pub(crate) struct ScopedStorage {
    inner: ForeignStorage,
    prefix: String,
}

impl ScopedStorage {
    pub(crate) fn anisette(store: Arc<dyn SecureStore>, server_url: &str) -> Self {
        let default = isideload::anisette::remote_v3::DEFAULT_ANISETTE_V3_URL;
        let normalized = server_url.trim().trim_end_matches('/').to_lowercase();
        let prefix = if normalized == default.trim_end_matches('/').to_lowercase() {
            String::new()
        } else {
            let host = normalized
                .trim_start_matches("https://")
                .trim_start_matches("http://")
                .to_string();
            format!("anisette@{host}/")
        };
        Self { inner: ForeignStorage(store), prefix }
    }

    fn key(&self, key: &str) -> String {
        format!("{}{key}", self.prefix)
    }
}

impl SideloadingStorage for ScopedStorage {
    fn store(&self, key: &str, value: &str) -> Result<(), Report> {
        self.inner.store(&self.key(key), value)
    }

    fn retrieve(&self, key: &str) -> Result<Option<String>, Report> {
        self.inner.retrieve(&self.key(key))
    }

    fn delete(&self, key: &str) -> Result<(), Report> {
        self.inner.delete(&self.key(key))
    }
}
