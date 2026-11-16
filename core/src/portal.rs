//! Developer portal: signing certificate, device registration, App ID usage,
//! and the p12 + mobileprovision export for other sideloaders.

use std::io::Write as _;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::{SystemTime, UNIX_EPOCH};

use isideload::dev::certificates::DevelopmentCertificate;
use isideload::dev::developer_session::{AppIdsApi, DevicesApi};
use isideload::sideload::builder::MaxCertsBehavior;
use isideload::sideload::cert_identity::CertificateIdentity;
use zip::write::SimpleFileOptions;

use crate::auth::SESSION;
use crate::storage::ForeignStorage;
use crate::{CoreError, core};

/// Name Apple shows for certificates this app creates. Matching on it lets
/// the app reuse its own certificate instead of making a new one each time.
pub(crate) const MACHINE_NAME: &str = "Signer";

/// Wildcard App ID used for exports; its profile covers any bundle ID.
const WILDCARD_IDENTIFIER: &str = "*";
const WILDCARD_NAME: &str = "Signer Wildcard";

// ---------- types shared with Swift ----------

#[derive(Debug, Clone, uniffi::Record)]
pub struct CertificateInfo {
    pub serial_number: String,
    pub machine_name: String,
    /// Unix seconds.
    pub expires_at: i64,
}

/// A certificate already on the team, offered for revocation when Apple's
/// certificate limit is reached.
#[derive(Debug, Clone, uniffi::Record)]
pub struct PortalCertificate {
    pub serial_number: String,
    pub name: Option<String>,
    pub machine_name: Option<String>,
    pub expires_at: Option<i64>,
}

/// Implemented in Swift. Return the serial numbers to revoke, or an empty
/// list to cancel. Revoking breaks every app signed with that certificate.
#[uniffi::export(with_foreign)]
#[async_trait::async_trait]
pub trait CertificateLimitHandler: Send + Sync {
    async fn choose_certificates_to_revoke(&self, certificates: Vec<PortalCertificate>) -> Vec<String>;
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct PairingInfo {
    pub udid: String,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct AppIdUsage {
    pub registered: u32,
    /// Only reported for limited (free) teams.
    pub max_quantity: Option<u64>,
    pub available_quantity: Option<i64>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct SigningExport {
    pub zip_path: String,
    pub profile_name: String,
    /// Unix seconds.
    pub profile_expires_at: i64,
    pub certificate: CertificateInfo,
}

// ---------- helpers ----------

pub(crate) fn unix(time: SystemTime) -> i64 {
    time.duration_since(UNIX_EPOCH).map(|d| d.as_secs() as i64).unwrap_or(0)
}

fn certificate_info(identity: &CertificateIdentity) -> CertificateInfo {
    let not_after = identity.certificate.tbs_certificate.validity.not_after.to_unix_duration();
    CertificateInfo {
        serial_number: identity.get_serial_number(),
        machine_name: identity.machine_name.clone(),
        expires_at: not_after.as_secs() as i64,
    }
}

fn to_portal(cert: &DevelopmentCertificate) -> PortalCertificate {
    PortalCertificate {
        serial_number: cert.serial_number.clone().unwrap_or_default(),
        name: cert.name.clone(),
        machine_name: cert.machine_name.clone(),
        expires_at: cert.expiration_date.map(|d| unix(d.into())),
    }
}

/// Adapts the Swift revoke prompt to isideload's max-certs callback.
pub(crate) fn cert_prompt(
    handler: Arc<dyn CertificateLimitHandler>,
) -> impl isideload::util::callbacks::MaxCertsCallback {
    move |certs: Vec<DevelopmentCertificate>| {
        let handler = handler.clone();
        async move {
            let offered = certs.iter().map(to_portal).collect::<Vec<_>>();
            let chosen = handler.choose_certificates_to_revoke(offered).await;
            if chosen.is_empty() {
                tracing::info!("Certificate revocation cancelled");
                Ok::<_, rootcause::Report>(None)
            } else {
                tracing::warn!("Revoking {} certificate(s): {}", chosen.len(), chosen.join(", "));
                Ok(Some(chosen))
            }
        }
    }
}

/// Gets this app's certificate (reusing the stored private key and a matching
/// certificate on the team), creating one if needed. When Apple's limit is
/// hit, `handler` decides what to revoke.
async fn retrieve_identity(
    team_id: &str,
    handler: Arc<dyn CertificateLimitHandler>,
) -> Result<CertificateIdentity, CoreError> {
    let storage = ForeignStorage(core()?.secure_store.clone());
    let mut guard = SESSION.lock().await;
    let session = guard.as_mut().ok_or(CoreError::NotSignedIn)?;
    let team = session.team(team_id)?;
    let email = session.info.email.clone();

    let prompt = cert_prompt(handler);

    CertificateIdentity::retrieve(
        MACHINE_NAME,
        &email,
        &mut session.dev,
        &team,
        &storage,
        &MaxCertsBehavior::Prompt(prompt),
    )
    .await
    .map_err(CoreError::auth)
}

pub(crate) fn spawn<F, T>(future: F) -> Result<tokio::task::JoinHandle<Result<T, CoreError>>, CoreError>
where
    F: Future<Output = Result<T, CoreError>> + Send + 'static,
    T: Send + 'static,
{
    Ok(core()?.runtime.spawn(future))
}

pub(crate) async fn join<T>(handle: tokio::task::JoinHandle<Result<T, CoreError>>) -> Result<T, CoreError> {
    handle.await.map_err(|e| CoreError::internal(format!("task failed: {e}")))?
}

// ---------- exported API ----------

/// Makes sure this app has a development certificate on the team.
#[uniffi::export]
pub async fn ensure_certificate(
    team_id: String,
    handler: Arc<dyn CertificateLimitHandler>,
) -> Result<CertificateInfo, CoreError> {
    join(spawn(async move {
        let identity = retrieve_identity(&team_id, handler).await?;
        let info = certificate_info(&identity);
        tracing::info!("Certificate {} ready, machine name {}", info.serial_number, info.machine_name);
        Ok(info)
    })?)
    .await
}

/// Reads the UDID out of a lockdown pairing file (iloader, idevice_pair,
/// jitterbugpair). iloader's iOS 17.4+ files also carry RemotePairing keys;
/// those are fine. RemotePairing-only files (StikDebug/Madeira JIT) have no
/// UDID and can't be used for installs, so they get a specific error.
#[uniffi::export]
pub fn read_pairing_file(data: Vec<u8>) -> Result<PairingInfo, CoreError> {
    let value = plist::Value::from_reader(std::io::Cursor::new(data)).map_err(|_| {
        CoreError::internal("That file isn't a pairing file (it isn't a property list).")
    })?;
    let dict = value
        .as_dictionary()
        .ok_or_else(|| CoreError::internal("That file isn't a pairing file."))?;

    let has = |key: &str| dict.contains_key(key);
    let is_lockdown = has("HostID") && has("DeviceCertificate");
    let is_remote_pairing = has("public_key") && has("private_key") && has("identifier");

    if !is_lockdown {
        if is_remote_pairing {
            return Err(CoreError::internal(
                "This is a RemotePairing (RPPairing) file, the kind StikDebug and Madeira use for JIT. \
                 Signer needs the lockdown pairing file from iloader (select your device, then export the pairing file) \
                 or idevice_pair.",
            ));
        }
        let mut keys: Vec<&str> = dict.keys().map(String::as_str).collect();
        keys.sort_unstable();
        keys.truncate(12);
        return Err(CoreError::internal(format!(
            "That file isn't a lockdown pairing file. Keys found: {}",
            if keys.is_empty() { "none".to_string() } else { keys.join(", ") }
        )));
    }

    let udid = dict
        .get("UDID")
        .and_then(|v| v.as_string())
        .filter(|u| !u.is_empty())
        .ok_or_else(|| {
            CoreError::internal("This pairing file has no UDID. Export it again with iloader, which adds it.")
        })?;
    tracing::info!(
        "Pairing file OK (lockdown{})",
        if is_remote_pairing { " + RemotePairing" } else { "" }
    );
    Ok(PairingInfo { udid: udid.to_string() })
}

/// Registers this device on the team (no-op if it already is).
#[uniffi::export]
pub async fn register_device(team_id: String, name: String, udid: String) -> Result<(), CoreError> {
    join(spawn(async move {
        let mut guard = SESSION.lock().await;
        let session = guard.as_mut().ok_or(CoreError::NotSignedIn)?;
        let team = session.team(&team_id)?;
        session
            .dev
            .ensure_device_registered(&team, &name, &udid, None)
            .await
            .map_err(CoreError::auth)
    })?)
    .await
}

#[uniffi::export]
pub async fn app_id_usage(team_id: String) -> Result<AppIdUsage, CoreError> {
    join(spawn(async move {
        let mut guard = SESSION.lock().await;
        let session = guard.as_mut().ok_or(CoreError::NotSignedIn)?;
        let team = session.team(&team_id)?;
        let list = session.dev.list_app_ids(&team, None).await.map_err(CoreError::auth)?;
        Ok(AppIdUsage {
            registered: list.app_ids.len() as u32,
            max_quantity: list.max_quantity,
            available_quantity: list.available_quantity,
        })
    })?)
    .await
}

/// Builds a zip with the certificate (.p12) and a wildcard provisioning
/// profile (.mobileprovision) for use in other sideloaders like KSign/ESign/
/// Feather. Requires a paid Apple Developer Program team: Apple doesn't let
/// free teams create wildcard App IDs.
#[uniffi::export]
pub async fn export_signing_bundle(
    team_id: String,
    device_name: String,
    udid: String,
    p12_password: String,
    handler: Arc<dyn CertificateLimitHandler>,
) -> Result<SigningExport, CoreError> {
    join(spawn(async move {
        let identity = retrieve_identity(&team_id, handler).await?;
        let certificate = certificate_info(&identity);

        let profile = {
            let mut guard = SESSION.lock().await;
            let session = guard.as_mut().ok_or(CoreError::NotSignedIn)?;
            let team = session.team(&team_id)?;
            let dev = &mut session.dev;

            dev.ensure_device_registered(&team, &device_name, &udid, None)
                .await
                .map_err(CoreError::auth)?;

            let list = dev.list_app_ids(&team, None).await.map_err(CoreError::auth)?;
            let app_id = match list.app_ids.iter().find(|a| a.identifier == WILDCARD_IDENTIFIER) {
                Some(existing) => {
                    tracing::info!("Using existing wildcard App ID");
                    existing.clone()
                }
                None => match dev.add_app_id(&team, WILDCARD_NAME, WILDCARD_IDENTIFIER, None).await {
                    Ok(created) => {
                        tracing::info!("Created wildcard App ID");
                        created
                    }
                    Err(e) => {
                        tracing::error!("Creating wildcard App ID failed: {e}");
                        return Err(CoreError::Auth {
                            message: "Apple refused to create a wildcard App ID. Exporting a p12 + mobileprovision needs a paid Apple Developer Program account; free accounts can't do this.".into(),
                        });
                    }
                },
            };

            let profile = dev
                .download_team_provisioning_profile(&team, &app_id, None)
                .await
                .map_err(CoreError::auth)?;
            if profile.is_free_provisioning_profile == Some(true) {
                return Err(CoreError::Auth {
                    message: "This is a free account. Exported profiles only work with a paid Apple Developer Program account.".into(),
                });
            }
            profile
        };

        let p12 = identity.as_p12(&p12_password).await.map_err(CoreError::auth)?;
        let profile_expires_at = unix(profile.date_expire.into());

        let dir = core()?.storage_dir.join("exports");
        let _ = std::fs::remove_dir_all(&dir); // keep only the latest export
        std::fs::create_dir_all(&dir).map_err(CoreError::internal)?;
        let base = format!("Signer-{team_id}");
        let zip_path: PathBuf = dir.join(format!("{base}.zip"));

        let readme = format!(
            "Signer export\n\
             =============\n\n\
             {base}.p12               certificate + private key\n\
             {base}.mobileprovision   wildcard provisioning profile ({profile_name})\n\n\
             p12 password: {p12_password}\n\
             Team: {team_id}\n\
             Certificate serial: {serial}\n\
             Certificate expires: {cert_exp} (unix)\n\
             Profile expires: {profile_exp} (unix)\n\
             Device registered: {device_name} ({udid})\n\n\
             Import both files into KSign, ESign, Feather or any sideloader that\n\
             takes a p12 + mobileprovision. Only devices registered on the team\n\
             can install apps signed with this profile.\n\n\
             Keep this zip private: anyone with it can sign apps as your team.\n\
             Revoking the certificate on developer.apple.com breaks every app\n\
             signed with it.\n",
            profile_name = profile.name,
            serial = certificate.serial_number,
            cert_exp = certificate.expires_at,
            profile_exp = profile_expires_at,
        );

        let write = || -> zip::result::ZipResult<()> {
            let file = std::fs::File::create(&zip_path)?;
            let mut zip = zip::ZipWriter::new(file);
            let options = SimpleFileOptions::default()
                .compression_method(zip::CompressionMethod::Deflated)
                .unix_permissions(0o600);
            zip.start_file(format!("{base}.p12"), options)?;
            zip.write_all(&p12)?;
            zip.start_file(format!("{base}.mobileprovision"), options)?;
            zip.write_all(profile.encoded_profile.as_ref())?;
            zip.start_file("README.txt", options)?;
            zip.write_all(readme.as_bytes())?;
            zip.finish()?;
            Ok(())
        };
        write().map_err(|e| CoreError::internal(format!("Failed to write zip: {e}")))?;

        tracing::info!("Exported signing bundle with profile \"{}\"", profile.name);
        Ok(SigningExport {
            zip_path: zip_path.display().to_string(),
            profile_name: profile.name.clone(),
            profile_expires_at,
            certificate,
        })
    })?)
    .await
}

#[cfg(test)]
mod tests {
    use super::read_pairing_file;

    fn plist_bytes(entries: &[(&str, plist::Value)]) -> Vec<u8> {
        let mut dict = plist::Dictionary::new();
        for (k, v) in entries {
            dict.insert(k.to_string(), v.clone());
        }
        let mut out = Vec::new();
        plist::Value::Dictionary(dict).to_writer_xml(&mut out).unwrap();
        out
    }

    #[test]
    fn reads_udid() {
        let data = plist_bytes(&[
            ("HostID", "ABC".into()),
            ("DeviceCertificate", plist::Value::Data(vec![1, 2, 3])),
            ("UDID", "00008000-000A1B2C3D4E5F60".into()),
        ]);
        assert_eq!(read_pairing_file(data).unwrap().udid, "00008000-000A1B2C3D4E5F60");
    }

    #[test]
    fn reads_udid_from_combined_iloader_file() {
        let data = plist_bytes(&[
            ("HostID", "ABC".into()),
            ("DeviceCertificate", plist::Value::Data(vec![1, 2, 3])),
            ("UDID", "00008000-000A1B2C3D4E5F60".into()),
            ("public_key", plist::Value::Data(vec![0; 32])),
            ("private_key", plist::Value::Data(vec![0; 32])),
            ("identifier", "iloader-abc123".into()),
        ]);
        assert_eq!(read_pairing_file(data).unwrap().udid, "00008000-000A1B2C3D4E5F60");
    }

    #[test]
    fn explains_remote_pairing_only_file() {
        let data = plist_bytes(&[
            ("public_key", plist::Value::Data(vec![0; 32])),
            ("private_key", plist::Value::Data(vec![0; 32])),
            ("identifier", "madeira".into()),
        ]);
        let err = read_pairing_file(data).unwrap_err().to_string();
        assert!(err.contains("RemotePairing"), "{err}");
    }

    #[test]
    fn lists_keys_for_unknown_plist() {
        let data = plist_bytes(&[("UDID", "x".into()), ("Foo", "y".into())]);
        let err = read_pairing_file(data).unwrap_err().to_string();
        assert!(err.contains("Foo") && err.contains("UDID"), "{err}");
        assert!(read_pairing_file(b"not a plist".to_vec()).is_err());
    }

    #[test]
    fn requires_udid() {
        let data = plist_bytes(&[
            ("HostID", "ABC".into()),
            ("DeviceCertificate", plist::Value::Data(vec![1])),
        ]);
        assert!(read_pairing_file(data).is_err());
    }
}
