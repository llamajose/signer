//! Read-mostly view of the Apple developer portal: App IDs, certificates,
//! devices, app groups and provisioning profiles, plus a few safe actions.

use std::fs;
use std::path::PathBuf;

use isideload::dev::developer_session::{
    AppGroupsApi, AppIdsApi, CertificatesApi, DeveloperSession, DeveloperTeam, DevicesApi,
};
use isideload::dev::device_type::dev_url;
use plist::{Dictionary, Value};

use crate::auth::SESSION;
use crate::portal::{MACHINE_NAME, join, spawn, unix};
use crate::{CoreError, core};

// ---------- types shared with Swift ----------

#[derive(Debug, Clone, uniffi::Record)]
pub struct PortalFeature {
    pub key: String,
    /// Friendly name when known, otherwise the raw key.
    pub name: String,
    pub value: String,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct PortalAppId {
    pub app_id_id: String,
    pub identifier: String,
    pub name: String,
    /// "<TEAMID>.<identifier>", the form used in entitlements.
    pub full_identifier: String,
    pub is_wildcard: bool,
    /// Free accounts only.
    pub expires_at: Option<i64>,
    pub features: Vec<PortalFeature>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct PortalCertificateDetail {
    pub serial_number: String,
    pub certificate_id: Option<String>,
    pub name: Option<String>,
    pub machine_name: Option<String>,
    pub machine_id: Option<String>,
    pub platform: Option<String>,
    pub type_name: Option<String>,
    pub status: Option<String>,
    pub expires_at: Option<i64>,
    /// Created by this app (machine name "Signer").
    pub is_signer: bool,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct PortalDevice {
    pub name: Option<String>,
    pub udid: String,
    pub device_id: Option<String>,
    pub status: Option<String>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct PortalAppGroup {
    pub name: Option<String>,
    pub identifier: String,
    pub group_id: String,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct PortalProfile {
    pub profile_id: Option<String>,
    pub uuid: Option<String>,
    pub name: String,
    pub app_identifier: Option<String>,
    pub profile_type: Option<String>,
    pub status: Option<String>,
    pub expires_at: Option<i64>,
    pub device_count: Option<u32>,
    /// Saved .mobileprovision ready to share, when we have the bytes.
    pub local_path: Option<String>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct PortalSnapshot {
    pub app_ids: Vec<PortalAppId>,
    pub app_id_max: Option<u64>,
    pub app_id_available: Option<i64>,
    pub certificates: Vec<PortalCertificateDetail>,
    pub devices: Vec<PortalDevice>,
    pub app_groups: Vec<PortalAppGroup>,
    pub profiles: Vec<PortalProfile>,
    /// False when Apple refused to list profiles and these come from apps
    /// Signer signed itself.
    pub profiles_from_apple: bool,
    /// One line per section that failed; the rest still loads.
    pub errors: Vec<String>,
}

// ---------- helpers ----------

fn feature_name(key: &str) -> &str {
    match key {
        "APG3427HIY" => "App Groups",
        "push" => "Push Notifications",
        "gameCenter" => "Game Center",
        "inAppPurchase" => "In-App Purchase",
        "dataProtection" => "Data Protection",
        "iCloud" => "iCloud",
        "IAD53UNK2F" => "Inter-App Audio",
        "SKC3T5S89Y" => "Associated Domains",
        "HK421J6T7P" => "HealthKit",
        "homeKit" => "HomeKit",
        "WC421J6T7P" => "Wireless Accessory",
        "passbook" => "Wallet",
        "SI015DKUHP" => "Siri",
        "NWEXT04537" => "Network Extensions",
        "V66P55NK2I" => "Personal VPN",
        "multitasking" => "Multipath",
        "MP49FN762P" => "Multipath",
        "OM633U5T5G" => "Hotspot",
        "NFCTRMAY17" => "NFC Tag Reading",
        "INCREASED_MEMORY_LIMIT" | "increasedMemoryLimit" => "Increased Memory Limit",
        other => other,
    }
}

fn value_text(value: &Value) -> String {
    match value {
        Value::Boolean(b) => if *b { "On".into() } else { "Off".into() },
        Value::String(s) => s.clone(),
        Value::Integer(i) => i.to_string(),
        Value::Real(r) => r.to_string(),
        Value::Date(d) => unix((*d).into()).to_string(),
        Value::Array(a) => format!("{} item(s)", a.len()),
        Value::Dictionary(d) => format!("{} key(s)", d.len()),
        Value::Data(d) => format!("{} bytes", d.len()),
        _ => "?".into(),
    }
}

fn get_str(dict: &Dictionary, keys: &[&str]) -> Option<String> {
    keys.iter().find_map(|k| dict.get(*k).and_then(Value::as_string).map(str::to_string))
}

fn get_date(dict: &Dictionary, keys: &[&str]) -> Option<i64> {
    keys.iter().find_map(|k| dict.get(*k).and_then(Value::as_date).map(|d| unix(d.into())))
}

/// Fields read from inside a .mobileprovision (CMS-wrapped plist).
struct EmbeddedProfile {
    name: Option<String>,
    uuid: Option<String>,
    app_identifier: Option<String>,
    expires_at: Option<i64>,
    device_count: Option<u32>,
}

fn parse_profile_bytes(bytes: &[u8]) -> Option<EmbeddedProfile> {
    let start = bytes.windows(5).position(|w| w == b"<?xml")?;
    let end = bytes.windows(8).rposition(|w| w == b"</plist>")? + 8;
    let dict = Value::from_reader_xml(&bytes[start..end]).ok()?.into_dictionary()?;
    let app_identifier = dict
        .get("Entitlements")
        .and_then(Value::as_dictionary)
        .and_then(|e| e.get("application-identifier"))
        .and_then(Value::as_string)
        .map(str::to_string);
    Some(EmbeddedProfile {
        name: get_str(&dict, &["Name"]),
        uuid: get_str(&dict, &["UUID"]),
        app_identifier,
        expires_at: get_date(&dict, &["ExpirationDate"]),
        device_count: dict.get("ProvisionedDevices").and_then(Value::as_array).map(|a| a.len() as u32),
    })
}

fn profiles_dir() -> Result<PathBuf, CoreError> {
    let dir = core()?.storage_dir.join("profiles");
    fs::create_dir_all(&dir).map_err(CoreError::internal)?;
    Ok(dir)
}

fn safe_file_name(name: &str) -> String {
    name.chars()
        .map(|c| if c.is_alphanumeric() || "-_. ".contains(c) { c } else { '_' })
        .collect::<String>()
        .trim()
        .to_string()
}

fn save_profile(name: &str, bytes: &[u8]) -> Option<String> {
    let path = profiles_dir().ok()?.join(format!("{}.mobileprovision", safe_file_name(name)));
    fs::write(&path, bytes).ok()?;
    Some(path.display().to_string())
}

fn profile_from_apple(dict: &Dictionary) -> PortalProfile {
    let bytes = dict.get("encodedProfile").and_then(Value::as_data);
    let embedded = bytes.and_then(parse_profile_bytes);
    let name = get_str(dict, &["name"])
        .or_else(|| embedded.as_ref().and_then(|e| e.name.clone()))
        .unwrap_or_else(|| "Unnamed profile".into());
    let app_identifier = dict
        .get("appId")
        .and_then(Value::as_dictionary)
        .and_then(|a| get_str(a, &["identifier"]))
        .or_else(|| embedded.as_ref().and_then(|e| e.app_identifier.clone()));
    PortalProfile {
        profile_id: get_str(dict, &["provisioningProfileId"]),
        uuid: get_str(dict, &["UUID", "uuid"]).or_else(|| embedded.as_ref().and_then(|e| e.uuid.clone())),
        app_identifier,
        profile_type: get_str(dict, &["type", "distributionMethod"]),
        status: get_str(dict, &["status"]),
        expires_at: get_date(dict, &["dateExpire", "expirationDate"])
            .or_else(|| embedded.as_ref().and_then(|e| e.expires_at)),
        device_count: dict
            .get("deviceCount")
            .and_then(Value::as_unsigned_integer)
            .map(|n| n as u32)
            .or_else(|| dict.get("devices").and_then(Value::as_array).map(|a| a.len() as u32))
            .or_else(|| embedded.as_ref().and_then(|e| e.device_count)),
        local_path: bytes.and_then(|b| save_profile(&name, b)),
        name,
    }
}

/// Profiles embedded in apps Signer signed (fallback when Apple won't list).
fn local_profiles() -> Vec<PortalProfile> {
    let Ok(core) = core() else { return Vec::new() };
    let mut out: Vec<PortalProfile> = Vec::new();
    let Ok(apps) = fs::read_dir(core.storage_dir.join("apps")) else { return out };
    for app in apps.flatten() {
        // The copy next to the app survives its unpacked Payload being removed.
        let mut paths = vec![app.path().join("embedded.mobileprovision")];
        if let Ok(payload) = fs::read_dir(app.path().join("Payload")) {
            paths.extend(payload.flatten().map(|b| b.path().join("embedded.mobileprovision")));
        }
        for path in paths {
            let Ok(bytes) = fs::read(&path) else { continue };
            let Some(e) = parse_profile_bytes(&bytes) else { continue };
            if out.iter().any(|p| p.uuid.is_some() && p.uuid == e.uuid) {
                continue;
            }
            out.push(PortalProfile {
                profile_id: None,
                name: e.name.clone().unwrap_or_else(|| "Unnamed profile".into()),
                uuid: e.uuid,
                app_identifier: e.app_identifier,
                profile_type: None,
                status: None,
                expires_at: e.expires_at,
                device_count: e.device_count,
                local_path: Some(path.display().to_string()),
            });
        }
    }
    out
}

async fn list_profiles_from_apple(
    dev: &mut DeveloperSession,
    team: &DeveloperTeam,
) -> Result<Vec<PortalProfile>, CoreError> {
    let mut body = Dictionary::new();
    body.insert("teamId".into(), Value::String(team.team_id.clone()));
    body.insert("includeInactiveProfiles".into(), Value::Boolean(true));
    let response = dev
        .send_dev_request_no_response(&dev_url("listProvisioningProfiles", None), body)
        .await
        .map_err(CoreError::auth)?;
    let list = response
        .get("provisioningProfiles")
        .and_then(Value::as_array)
        .ok_or_else(|| {
            let keys: Vec<_> = response.keys().cloned().collect();
            CoreError::internal(format!("Unexpected profile list response (keys: {})", keys.join(", ")))
        })?;
    if let Some(first) = list.first().and_then(Value::as_dictionary) {
        let keys: Vec<_> = first.keys().cloned().collect();
        tracing::info!("Profile fields from Apple: {}", keys.join(", "));
    }
    let _ = fs::remove_dir_all(profiles_dir()?); // drop stale copies
    Ok(list.iter().filter_map(Value::as_dictionary).map(profile_from_apple).collect())
}

fn section_error(section: &str, e: CoreError) -> String {
    let message = format!("{section}: {e}");
    tracing::warn!("{message}");
    message
}

// ---------- exported API ----------

/// Loads everything visible for the team. Sections fail independently.
#[uniffi::export]
pub async fn fetch_portal(team_id: String) -> Result<PortalSnapshot, CoreError> {
    join(spawn(async move {
        let mut guard = SESSION.lock().await;
        let session = guard.as_mut().ok_or(CoreError::NotSignedIn)?;
        let team = session.team(&team_id)?;
        let dev = &mut session.dev;
        let mut errors = Vec::new();

        let (app_ids, app_id_max, app_id_available) = match dev.list_app_ids(&team, None).await {
            Ok(list) => {
                let ids = list
                    .app_ids
                    .into_iter()
                    .map(|a| {
                        let mut features: Vec<PortalFeature> = a
                            .features
                            .iter()
                            .map(|(k, v)| PortalFeature {
                                key: k.clone(),
                                name: feature_name(k).to_string(),
                                value: value_text(v),
                            })
                            .collect();
                        features.sort_by(|x, y| x.name.cmp(&y.name));
                        PortalAppId {
                            full_identifier: format!("{}.{}", team.team_id, a.identifier),
                            is_wildcard: a.identifier.ends_with('*'),
                            expires_at: a.expiration_date.map(|d| unix(d.into())),
                            app_id_id: a.app_id_id,
                            identifier: a.identifier,
                            name: a.name,
                            features,
                        }
                    })
                    .collect::<Vec<_>>();
                (ids, list.max_quantity, list.available_quantity)
            }
            Err(e) => {
                errors.push(section_error("App IDs", CoreError::auth(e)));
                (Vec::new(), None, None)
            }
        };

        let certificates = match dev.list_all_development_certs(&team, None).await {
            Ok(certs) => certs
                .into_iter()
                .map(|c| PortalCertificateDetail {
                    serial_number: c.serial_number.clone().unwrap_or_default(),
                    certificate_id: c.certificate_id,
                    is_signer: c.machine_name.as_deref() == Some(MACHINE_NAME),
                    name: c.name,
                    machine_name: c.machine_name,
                    machine_id: c.machine_id,
                    platform: c.certificate_platform,
                    type_name: c.certificate_type.and_then(|t| t.name),
                    status: c.status,
                    expires_at: c.expiration_date.map(|d| unix(d.into())),
                })
                .collect(),
            Err(e) => {
                errors.push(section_error("Certificates", CoreError::auth(e)));
                Vec::new()
            }
        };

        let devices = match dev.list_devices(&team, None).await {
            Ok(devices) => devices
                .into_iter()
                .map(|d| PortalDevice {
                    name: d.name,
                    udid: d.device_number,
                    device_id: d.device_id,
                    status: d.status,
                })
                .collect(),
            Err(e) => {
                errors.push(section_error("Devices", CoreError::auth(e)));
                Vec::new()
            }
        };

        let app_groups = match dev.list_app_groups(&team, None).await {
            Ok(groups) => groups
                .into_iter()
                .map(|g| PortalAppGroup { name: g.name, identifier: g.identifier, group_id: g.application_group })
                .collect(),
            Err(e) => {
                errors.push(section_error("App groups", CoreError::auth(e)));
                Vec::new()
            }
        };

        let (profiles, profiles_from_apple) = match list_profiles_from_apple(dev, &team).await {
            Ok(profiles) => (profiles, true),
            Err(e) => {
                errors.push(section_error(
                    "Profiles (showing ones from apps Signer signed instead)",
                    e,
                ));
                (local_profiles(), false)
            }
        };

        tracing::info!(
            "Portal: {} App IDs, {} certificates, {} devices, {} app groups, {} profiles",
            app_ids.len(), certificates.len(), devices.len(), app_groups.len(), profiles.len()
        );
        Ok(PortalSnapshot {
            app_ids,
            app_id_max,
            app_id_available,
            certificates,
            devices,
            app_groups,
            profiles,
            profiles_from_apple,
            errors,
        })
    })?)
    .await
}

#[uniffi::export]
pub async fn portal_add_app_id(team_id: String, name: String, identifier: String) -> Result<(), CoreError> {
    join(spawn(async move {
        let mut guard = SESSION.lock().await;
        let session = guard.as_mut().ok_or(CoreError::NotSignedIn)?;
        let team = session.team(&team_id)?;
        session
            .dev
            .add_app_id(&team, name.trim(), identifier.trim(), None)
            .await
            .map_err(CoreError::auth)?;
        tracing::info!("Added App ID {}", identifier.trim());
        Ok(())
    })?)
    .await
}

#[uniffi::export]
pub async fn portal_delete_app_id(team_id: String, app_id_id: String) -> Result<(), CoreError> {
    join(spawn(async move {
        let mut guard = SESSION.lock().await;
        let session = guard.as_mut().ok_or(CoreError::NotSignedIn)?;
        let team = session.team(&team_id)?;
        session.dev.delete_app_id(&team, &app_id_id, None).await.map_err(CoreError::auth)?;
        tracing::warn!("Deleted App ID {app_id_id}");
        Ok(())
    })?)
    .await
}

#[uniffi::export]
pub async fn portal_add_device(team_id: String, name: String, udid: String) -> Result<(), CoreError> {
    join(spawn(async move {
        let mut guard = SESSION.lock().await;
        let session = guard.as_mut().ok_or(CoreError::NotSignedIn)?;
        let team = session.team(&team_id)?;
        session
            .dev
            .add_device(&team, name.trim(), udid.trim(), None)
            .await
            .map_err(CoreError::auth)?;
        tracing::info!("Registered device {}", udid.trim());
        Ok(())
    })?)
    .await
}

#[uniffi::export]
pub async fn portal_revoke_certificate(team_id: String, serial_number: String) -> Result<(), CoreError> {
    join(spawn(async move {
        let mut guard = SESSION.lock().await;
        let session = guard.as_mut().ok_or(CoreError::NotSignedIn)?;
        let team = session.team(&team_id)?;
        session
            .dev
            .revoke_development_cert(&team, &serial_number, None)
            .await
            .map_err(CoreError::auth)?;
        tracing::warn!("Revoked certificate {serial_number}");
        Ok(())
    })?)
    .await
}

/// Downloads one profile by ID and returns the saved file path.
#[uniffi::export]
pub async fn portal_download_profile(team_id: String, profile_id: String) -> Result<String, CoreError> {
    join(spawn(async move {
        let mut guard = SESSION.lock().await;
        let session = guard.as_mut().ok_or(CoreError::NotSignedIn)?;
        let team = session.team(&team_id)?;
        let mut body = Dictionary::new();
        body.insert("teamId".into(), Value::String(team.team_id.clone()));
        body.insert("provisioningProfileId".into(), Value::String(profile_id.clone()));
        let response = session
            .dev
            .send_dev_request_no_response(&dev_url("downloadProvisioningProfile", None), body)
            .await
            .map_err(CoreError::auth)?;
        let profile = response
            .get("provisioningProfile")
            .and_then(Value::as_dictionary)
            .ok_or_else(|| CoreError::internal("Apple returned no profile"))?;
        let bytes = profile
            .get("encodedProfile")
            .and_then(Value::as_data)
            .ok_or_else(|| CoreError::internal("Apple returned a profile without data"))?;
        let name = get_str(profile, &["name"]).unwrap_or(profile_id);
        save_profile(&name, bytes).ok_or_else(|| CoreError::internal("Couldn't save the profile"))
    })?)
    .await
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_embedded_profile() {
        let xml = br#"<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict>
            <key>Name</key><string>iOS Team Provisioning Profile: *</string>
            <key>UUID</key><string>ABC-123</string>
            <key>ExpirationDate</key><date>2027-01-01T00:00:00Z</date>
            <key>ProvisionedDevices</key><array><string>a</string><string>b</string></array>
            <key>Entitlements</key><dict><key>application-identifier</key><string>TEAM.*</string></dict>
            </dict></plist>"#;
        let mut wrapped = b"cms-header".to_vec();
        wrapped.extend_from_slice(xml);
        wrapped.extend_from_slice(b"sig");
        let p = parse_profile_bytes(&wrapped).unwrap();
        assert_eq!(p.name.as_deref(), Some("iOS Team Provisioning Profile: *"));
        assert_eq!(p.uuid.as_deref(), Some("ABC-123"));
        assert_eq!(p.app_identifier.as_deref(), Some("TEAM.*"));
        assert_eq!(p.device_count, Some(2));
        assert_eq!(p.expires_at, Some(1798761600));
    }

    #[test]
    fn file_names_are_safe() {
        assert_eq!(safe_file_name("iOS Team Provisioning Profile: *"), "iOS Team Provisioning Profile_ _");
        assert_eq!(safe_file_name("../../etc"), ".._.._etc");
    }

    #[test]
    fn feature_names() {
        assert_eq!(feature_name("APG3427HIY"), "App Groups");
        assert_eq!(feature_name("unknownKey"), "unknownKey");
        assert_eq!(value_text(&Value::Boolean(true)), "On");
    }
}
