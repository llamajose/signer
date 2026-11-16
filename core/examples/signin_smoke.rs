//! Host-side smoke test for the sign-in path (anisette + GrandSlam SRP).
//!
//!   cargo run -p signer-core --example signin_smoke -- <email> [password]
//!
//! With a fake email/password it should get as far as Apple rejecting the
//! credentials, which proves anisette provisioning and the auth flow work.
//! Secrets go to an in-memory store; nothing is persisted.

use std::collections::HashMap;
use std::sync::{Arc, Mutex};

use signer_core::*;

struct StdoutSink;
impl LogSink for StdoutSink {
    fn log(&self, level: LogLevel, target: String, message: String) {
        println!("[{level:?}] {target}: {message}");
    }
}

#[derive(Default)]
struct MemoryStore(Mutex<HashMap<String, String>>);
impl SecureStore for MemoryStore {
    fn get(&self, key: String) -> Option<String> {
        self.0.lock().unwrap().get(&key).cloned()
    }
    fn set(&self, key: String, value: String) -> bool {
        self.0.lock().unwrap().insert(key, value);
        true
    }
    fn remove(&self, key: String) {
        self.0.lock().unwrap().remove(&key);
    }
}

struct CancelOn2fa;
#[async_trait::async_trait]
impl TwoFactorHandler for CancelOn2fa {
    async fn request_code(&self, prompt: TwoFactorPrompt) -> TwoFactorAction {
        println!("2FA requested: {prompt:?} -> cancelling");
        TwoFactorAction::Cancel
    }
}

fn main() {
    let mut args = std::env::args().skip(1);
    let email = args.next().expect("usage: signin_smoke <email> [password]");
    let password = args.next().unwrap_or_else(|| "not-the-password".to_string());

    let dir = std::env::temp_dir().join("signer-smoke");
    let store = Arc::new(MemoryStore::default());
    init_core(dir.display().to_string(), Arc::new(StdoutSink), store.clone()).unwrap();

    let rt = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
    let result = rt.block_on(sign_in(email, password, default_anisette_url(), Arc::new(CancelOn2fa)));
    match result {
        Ok(info) => println!("SIGNED IN: {info:?}"),
        Err(e) => println!("RESULT: {e:?}"),
    }
    println!("store keys after run: {:?}", store.0.lock().unwrap().keys().collect::<Vec<_>>());
}
