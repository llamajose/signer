//! Apple ID sign-in (GrandSlam SRP + anisette + 2FA) and the developer session.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, LazyLock};

use isideload::anisette::AnisetteClientInfo;
use isideload::anisette::remote_v3::{DEFAULT_ANISETTE_V3_URL, RemoteV3AnisetteProvider};
use isideload::auth::apple_account::{
    AppleAccount, TwoFactorCallbackParams, TwoFactorCallbackResponse,
};
use isideload::dev::developer_session::{DeveloperSession, DeveloperTeam, TeamsApi};
use tokio::sync::Mutex;

use crate::storage::ScopedStorage;
use crate::{CoreError, core};

// ---------- types shared with Swift ----------

#[derive(Debug, Clone, uniffi::Record)]
pub struct TrustedPhone {
    pub id: u32,
    /// Masked by Apple, e.g. "(•••) •••-••12".
    pub number: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum TwoFactorMethod {
    /// Code was pushed to the user's trusted Apple devices.
    TrustedDevice,
    /// Code was sent by SMS to `selected_number_id`.
    Sms,
    /// The last method failed; the user has to pick devices or a number.
    Unknown,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct TwoFactorPrompt {
    pub method: TwoFactorMethod,
    pub numbers: Vec<TrustedPhone>,
    pub selected_number_id: Option<u32>,
    pub last_error: Option<String>,
}

#[derive(Debug, Clone, uniffi::Enum)]
pub enum TwoFactorAction {
    SubmitCode { code: String },
    SendSms { number_id: u32 },
    SendToDevices,
    Resend,
    Cancel,
}

/// Implemented in Swift: shows the 2FA sheet and returns what the user chose.
#[uniffi::export(with_foreign)]
#[async_trait::async_trait]
pub trait TwoFactorHandler: Send + Sync {
    async fn request_code(&self, prompt: TwoFactorPrompt) -> TwoFactorAction;
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct TeamInfo {
    pub team_id: String,
    pub name: Option<String>,
    /// e.g. "Individual", "Company/Organization", or the free "Personal Team" type.
    pub kind: Option<String>,
    pub status: Option<String>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct AccountInfo {
    pub email: String,
    pub first_name: Option<String>,
    pub last_name: Option<String>,
    pub teams: Vec<TeamInfo>,
}

// ---------- session state ----------

#[allow(dead_code)] // account is used by the signing step
pub(crate) struct Session {
    pub(crate) account: AppleAccount,
    pub(crate) dev: DeveloperSession,
    pub(crate) teams: Vec<DeveloperTeam>,
    pub(crate) info: AccountInfo,
}

impl Session {
    pub(crate) fn team(&self, team_id: &str) -> Result<DeveloperTeam, CoreError> {
        self.teams
            .iter()
            .find(|t| t.team_id == team_id)
            .cloned()
            .ok_or_else(|| CoreError::internal(format!("team {team_id} not found on this account")))
    }
}

pub(crate) static SESSION: LazyLock<Mutex<Option<Session>>> = LazyLock::new(|| Mutex::new(None));

/// Identity sent to Apple with every GrandSlam request.
///
/// Since 2026-11-19 gsa.apple.com answers 503 to any client info containing
/// `<macOS;` (iloader#1203, AltStore#1875); Apple's own frameworks still say
/// `Mac OS X`. It must be a current macOS (10.12.6 makes Apple accept a 2FA
/// code and then ask again), and the User-Agent has to match it.
fn client_info_override() -> AnisetteClientInfo {
    AnisetteClientInfo {
        client_info: "<MacBookAir10,1> <Mac OS X;27.3;26C5035r> <com.apple.AuthKit/1 (com.apple.akd/1.0)>"
            .to_string(),
        user_agent: "akd/1.0 CFNetwork/3896.300.31 Darwin/27.3.0".to_string(),
    }
}

fn normalize_url(url: &str) -> String {
    let url = url.trim().trim_end_matches('/');
    if url.is_empty() {
        DEFAULT_ANISETTE_V3_URL.to_string()
    } else if url.starts_with("http://") || url.starts_with("https://") {
        url.to_string()
    } else {
        format!("https://{url}")
    }
}

impl From<TwoFactorCallbackParams> for TwoFactorPrompt {
    fn from(p: TwoFactorCallbackParams) -> Self {
        let method = if p.unknown {
            TwoFactorMethod::Unknown
        } else if p.sms {
            TwoFactorMethod::Sms
        } else {
            TwoFactorMethod::TrustedDevice
        };
        TwoFactorPrompt {
            method,
            numbers: p
                .numbers
                .into_iter()
                .map(|n| TrustedPhone { id: n.id, number: n.number_with_dial_code })
                .collect(),
            selected_number_id: p.selected_number_id,
            last_error: p.last_error,
        }
    }
}

// ---------- exported API ----------

#[uniffi::export]
pub fn default_anisette_url() -> String {
    DEFAULT_ANISETTE_V3_URL.to_string()
}

/// Signs in, completes 2FA through `handler`, opens a developer session and
/// lists teams. Replaces any existing session.
#[uniffi::export]
pub async fn sign_in(
    email: String,
    password: String,
    anisette_url: String,
    handler: Arc<dyn TwoFactorHandler>,
) -> Result<AccountInfo, CoreError> {
    let core = core()?;
    let store = core.secure_store.clone();
    core.runtime
        .spawn(async move { sign_in_inner(email, password, anisette_url, handler, store).await })
        .await
        .map_err(|e| CoreError::internal(format!("sign-in task failed: {e}")))?
}

async fn sign_in_inner(
    email: String,
    password: String,
    anisette_url: String,
    handler: Arc<dyn TwoFactorHandler>,
    store: Arc<dyn crate::storage::SecureStore>,
) -> Result<AccountInfo, CoreError> {
    let email = email.trim().to_lowercase();
    let anisette_url = normalize_url(&anisette_url);
    tracing::info!("Using anisette server {anisette_url}");

    let provider = || {
        Ok::<_, CoreError>(
            RemoteV3AnisetteProvider::default()
                .map_err(|e| CoreError::internal(format!("anisette setup failed: {e}")))?
                .set_serial_number("0".to_string())
                .set_storage(Box::new(ScopedStorage::anisette(store.clone(), &anisette_url)))
                .set_client_info_override(Some(client_info_override()))
                .set_url(&anisette_url),
        )
    };

    let cancelled = Arc::new(AtomicBool::new(false));
    let two_factor = {
        let cancelled = cancelled.clone();
        move |params: TwoFactorCallbackParams| {
            let handler = handler.clone();
            let cancelled = cancelled.clone();
            async move {
                let action = handler.request_code(params.into()).await;
                let response = match action {
                    TwoFactorAction::SubmitCode { code } => {
                        TwoFactorCallbackResponse::SubmitCode(code.trim().to_string())
                    }
                    TwoFactorAction::SendSms { number_id } => {
                        TwoFactorCallbackResponse::SendSms(number_id)
                    }
                    TwoFactorAction::SendToDevices => TwoFactorCallbackResponse::SendToDevices,
                    TwoFactorAction::Resend => TwoFactorCallbackResponse::ResendCode,
                    TwoFactorAction::Cancel => {
                        cancelled.store(true, Ordering::SeqCst);
                        TwoFactorCallbackResponse::Abort
                    }
                };
                Ok::<_, rootcause::Report>(response)
            }
        }
    };

    let mut login = AppleAccount::builder(&email)
        .anisette_provider(provider()?)
        .login(&password, two_factor.clone())
        .await;

    // -29004: Apple refuses this anisette identity before it looks at the
    // account. A new identity usually passes, so replace it and try once more.
    if login.as_ref().is_err_and(|e| e.to_string().contains("Auth error -29004")) {
        tracing::warn!("Apple refused the saved anisette identity (-29004); retrying with a new one");
        reset_anisette_state(anisette_url.clone())?;
        login = AppleAccount::builder(&email)
            .anisette_provider(provider()?)
            .login(&password, two_factor)
            .await;
    }

    let mut account = match login {
        Ok(account) => account,
        Err(_) if cancelled.load(Ordering::SeqCst) => return Err(CoreError::Cancelled),
        Err(e) => return Err(CoreError::auth(e)),
    };

    let mut dev = DeveloperSession::from_account(&mut account)
        .await
        .map_err(CoreError::auth)?;

    let teams = dev.list_teams().await.map_err(CoreError::auth)?;
    let team_infos = teams
        .iter()
        .map(|t| TeamInfo {
            team_id: t.team_id.clone(),
            name: t.name.clone(),
            kind: t.r#type.clone(),
            status: t.status.clone(),
        })
        .collect::<Vec<_>>();

    let (first_name, last_name) = match account.get_name() {
        Ok((first, last)) => (Some(first), Some(last)),
        Err(_) => (None, None),
    };

    let info = AccountInfo { email, first_name, last_name, teams: team_infos };
    tracing::info!("Signed in, {} team(s) available", info.teams.len());

    *SESSION.lock().await = Some(Session { account, dev, teams, info: info.clone() });
    Ok(info)
}

/// Drops the in-memory session. Anisette state stays so the next sign-in
/// doesn't look like a brand-new device to Apple.
#[uniffi::export]
pub async fn sign_out() {
    let had_session = SESSION.lock().await.take().is_some();
    if had_session {
        tracing::info!("Signed out");
    }
}

#[uniffi::export]
pub async fn current_account() -> Option<AccountInfo> {
    SESSION.lock().await.as_ref().map(|s| s.info.clone())
}

/// Forgets the saved anisette device data for one server, so Apple sees a new
/// device there next time (one 2FA prompt). Certificates and the saved
/// login are untouched.
#[uniffi::export]
pub fn reset_anisette_state(server_url: String) -> Result<(), CoreError> {
    use isideload::util::storage::SideloadingStorage;
    let store = crate::core()?.secure_store.clone();
    let url = normalize_url(&server_url);
    ScopedStorage::anisette(store, &url)
        .delete(isideload::anisette::remote_v3::ANISETTE_STATE_KEY)
        .map_err(|e| CoreError::internal(format!("Couldn't reset: {e}")))?;
    tracing::info!("Reset anisette device data for {url}");
    Ok(())
}
