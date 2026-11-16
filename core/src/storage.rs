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
