//! Signing with a .p12 certificate and .mobileprovision profiles (no Apple
//! ID): everything happens on the device.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use apple_codesign_quick::rustcrypto_cms::RustCryptoCmsSigner;
use apple_codesign_quick::{BundleSigningSettings, sign_bundle};
use der::Decode;
use der::asn1::ObjectIdentifier;
use p12_keystore::{KeyStore, KeyStoreEntry, Pkcs12ImportPolicy};
use plist::{Dictionary, Value};
use rsa::RsaPrivateKey;
use rsa::pkcs8::DecodePrivateKey;
use x509_cert::Certificate;

use crate::CoreError;
use crate::certstatus::{common_name, serial_hex};
use crate::signing::SignOptions;

/// What Swift passes for certificate signing (kept by Swift, password in the Keychain).
#[derive(Debug, Clone, uniffi::Record)]
pub struct CertificateSigning {
    pub p12: Vec<u8>,
    pub password: String,
    pub profiles: Vec<Vec<u8>>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct ImportedCertificate {
    pub common_name: Option<String>,
    pub team_id: Option<String>,
    pub serial_number: String,
    /// Unix seconds.
    pub expires_at: i64,
    pub certificate_der: Vec<u8>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ProfileKind {
    Development,
    AdHoc,
    Enterprise,
    AppStore,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct ProfileInfo {
    pub name: String,
    pub uuid: String,
    pub team_id: String,
    /// The App ID without the team prefix: "*", "com.example.*" or "com.example.app".
    pub app_id: String,
    pub kind: ProfileKind,
    /// Unix seconds.
    pub expires_at: i64,
    pub device_count: u32,
    /// Whether the given device can install apps signed with it (None if unknown).
    pub includes_device: Option<bool>,
    /// Serial numbers of the certificates it was made for.
    pub certificate_serials: Vec<String>,
    pub entitlement_keys: Vec<String>,
}

// ---------- p12 ----------

struct Identity {
    key: RsaPrivateKey,
    certificate: Certificate,
    extra: Vec<Certificate>,
}

fn load_identity(p12: &[u8], password: &str) -> Result<Identity, CoreError> {
    let store = KeyStore::from_pkcs12(p12, password, Pkcs12ImportPolicy::Relaxed).map_err(|e| {
        let text = e.to_string();
        if text.to_lowercase().contains("mac") || text.to_lowercase().contains("password") {
            CoreError::internal("Wrong password for this .p12.")
        } else {
            CoreError::internal(format!("That .p12 can't be read: {text}"))
        }
    })?;
    let (_, chain) = store
        .private_key_chain()
        .ok_or_else(|| CoreError::internal("That .p12 has no private key."))?;
    let key = RsaPrivateKey::from_pkcs8_der(chain.key().as_der())
        .map_err(|e| CoreError::internal(format!("The .p12's private key isn't an RSA key Signer can use: {e}")))?;

    let mut certs: Vec<Certificate> = chain
        .certs()
        .iter()
        .filter_map(|c| Certificate::from_der(c.as_der()).ok())
        .collect();
    if certs.is_empty() {
        // Some tools store the certificate as a separate bag.
        certs = store
            .entries()
            .filter_map(|(_, entry)| match entry {
                KeyStoreEntry::Certificate(c) => Certificate::from_der(c.as_der()).ok(),
                _ => None,
            })
            .collect();
    }
    // The leaf is the one that isn't a CA (Apple's leaves aren't self-issued).
    let leaf_index = certs
        .iter()
        .position(|c| common_name(c).is_some_and(|n| n.starts_with("Apple Development") || n.starts_with("iPhone")
            || n.starts_with("Apple Distribution")))
        .unwrap_or(0);
    if certs.is_empty() {
        return Err(CoreError::internal("That .p12 has no certificate."));
    }
    let certificate = certs.remove(leaf_index);
    Ok(Identity { key, certificate, extra: certs })
}

fn organizational_unit(cert: &Certificate) -> Option<String> {
    let ou = ObjectIdentifier::new_unwrap("2.5.4.11");
    cert.tbs_certificate.subject.0.iter().flat_map(|rdn| rdn.0.iter()).find(|atv| atv.oid == ou).and_then(|atv| {
        der::asn1::Utf8StringRef::try_from(&atv.value)
            .map(|s| s.as_str().to_string())
            .or_else(|_| der::asn1::PrintableStringRef::try_from(&atv.value).map(|s| s.as_str().to_string()))
            .ok()
    })
}

/// Reads a .p12 (checks the password) for the Certificates list.
#[uniffi::export]
pub fn read_p12(p12: Vec<u8>, password: String) -> Result<ImportedCertificate, CoreError> {
    use der::Encode;
    let identity = load_identity(&p12, &password)?;
    let cert = &identity.certificate;
    Ok(ImportedCertificate {
        common_name: common_name(cert),
        team_id: organizational_unit(cert),
        serial_number: serial_hex(cert),
        expires_at: cert.tbs_certificate.validity.not_after.to_unix_duration().as_secs() as i64,
        certificate_der: cert.to_der().map_err(CoreError::internal)?,
    })
}

// ---------- mobileprovision ----------

struct Profile {
    raw: Vec<u8>,
    info: ProfileInfo,
    entitlements: Dictionary,
    devices: Vec<String>,
    all_devices: bool,
    certificates: Vec<Vec<u8>>,
}

impl Profile {
    fn matches(&self, bundle_id: &str) -> bool {
        let id = self.info.app_id.as_str();
        if id == "*" {
            true
        } else if let Some(prefix) = id.strip_suffix('*') {
            bundle_id.starts_with(prefix)
        } else {
            id == bundle_id
        }
    }

    fn is_wildcard(&self) -> bool {
        self.info.app_id.ends_with('*')
    }

    fn includes(&self, udid: &str) -> bool {
        self.all_devices || self.devices.iter().any(|d| d.eq_ignore_ascii_case(udid))
    }
}

fn parse_profile(data: &[u8], udid: Option<&str>) -> Result<Profile, CoreError> {
    let start = find(data, b"<?xml").ok_or_else(|| CoreError::internal("That isn't a .mobileprovision file."))?;
    let end = find(&data[start..], b"</plist>")
        .map(|e| start + e + "</plist>".len())
        .ok_or_else(|| CoreError::internal("That .mobileprovision is damaged."))?;
    let dict = Value::from_reader_xml(&data[start..end])
        .ok()
        .and_then(Value::into_dictionary)
        .ok_or_else(|| CoreError::internal("That .mobileprovision is damaged."))?;

    let text = |key: &str| dict.get(key).and_then(Value::as_string).map(str::to_string);
    let team_id = dict
        .get("TeamIdentifier")
        .and_then(Value::as_array)
        .and_then(|a| a.first())
        .and_then(Value::as_string)
        .unwrap_or_default()
        .to_string();
    let entitlements = dict.get("Entitlements").and_then(Value::as_dictionary).cloned().unwrap_or_default();
    let full_app_id = entitlements
        .get("application-identifier")
        .and_then(Value::as_string)
        .unwrap_or_default()
        .to_string();
    let app_id = full_app_id
        .strip_prefix(&format!("{team_id}."))
        .map(str::to_string)
        .unwrap_or_else(|| full_app_id.split_once('.').map(|(_, rest)| rest.to_string()).unwrap_or_default());
    let devices: Vec<String> = dict
        .get("ProvisionedDevices")
        .and_then(Value::as_array)
        .map(|a| a.iter().filter_map(Value::as_string).map(str::to_string).collect())
        .unwrap_or_default();
    let all_devices = dict.get("ProvisionsAllDevices").and_then(Value::as_boolean).unwrap_or(false);
    let get_task_allow = entitlements.get("get-task-allow").and_then(Value::as_boolean).unwrap_or(false);
    let kind = if all_devices {
        ProfileKind::Enterprise
    } else if dict.contains_key("ProvisionedDevices") {
        if get_task_allow { ProfileKind::Development } else { ProfileKind::AdHoc }
    } else {
        ProfileKind::AppStore
    };
    let certificates: Vec<Vec<u8>> = dict
        .get("DeveloperCertificates")
        .and_then(Value::as_array)
        .map(|a| a.iter().filter_map(Value::as_data).map(<[u8]>::to_vec).collect())
        .unwrap_or_default();
    let certificate_serials = certificates
        .iter()
        .filter_map(|der| Certificate::from_der(der).ok())
        .map(|c| serial_hex(&c))
        .collect();
    let expires_at = dict
        .get("ExpirationDate")
        .and_then(Value::as_date)
        .map(|d| std::time::SystemTime::from(d))
        .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0);

    let includes_device = udid.map(|u| all_devices || devices.iter().any(|d| d.eq_ignore_ascii_case(u)));
    let info = ProfileInfo {
        name: text("Name").unwrap_or_else(|| "Profile".into()),
        uuid: text("UUID").unwrap_or_default(),
        team_id,
        app_id,
        kind,
        expires_at,
        device_count: devices.len() as u32,
        includes_device,
        certificate_serials,
        entitlement_keys: entitlements.keys().cloned().collect(),
    };
    Ok(Profile { raw: data.to_vec(), info, entitlements, devices, all_devices, certificates })
}

fn find(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    haystack.windows(needle.len()).position(|w| w == needle)
}

#[uniffi::export]
pub fn read_mobileprovision(data: Vec<u8>, device_udid: Option<String>) -> Result<ProfileInfo, CoreError> {
    Ok(parse_profile(&data, device_udid.as_deref())?.info)
}

// ---------- signing ----------

fn read_plist(path: &Path) -> Result<Dictionary, CoreError> {
    Value::from_file(path)
        .ok()
        .and_then(Value::into_dictionary)
        .ok_or_else(|| CoreError::internal(format!("Can't read {}", path.display())))
}

fn bundle_id(dir: &Path) -> Result<String, CoreError> {
    read_plist(&dir.join("Info.plist"))?
        .get("CFBundleIdentifier")
        .and_then(Value::as_string)
        .map(str::to_string)
        .ok_or_else(|| CoreError::internal(format!("{} has no bundle ID", dir.display())))
}

fn set_bundle_id(dir: &Path, id: &str) -> Result<(), CoreError> {
    let path = dir.join("Info.plist");
    let mut info = read_plist(&path)?;
    info.insert("CFBundleIdentifier".into(), Value::String(id.into()));
    Value::Dictionary(info).to_file_binary(&path).map_err(CoreError::internal)
}

fn entitlements_for(profile: &Profile, bundle_id: &str) -> Dictionary {
    let mut ents = profile.entitlements.clone();
    if profile.is_wildcard() {
        ents.insert(
            "application-identifier".into(),
            Value::String(format!("{}.{bundle_id}", profile.info.team_id)),
        );
    }
    ents
}

/// Signs an already-prepared app folder (options, icon and tweaks applied)
/// with a certificate. Returns warnings to show the user.
pub(crate) async fn sign_with_certificate(
    app_dir: &Path,
    signing: &CertificateSigning,
    options: &SignOptions,
) -> Result<Vec<String>, CoreError> {
    use der::Encode;
    let identity = load_identity(&signing.p12, &signing.password)?;
    let cert_der = identity.certificate.to_der().map_err(CoreError::internal)?;
    let serial = serial_hex(&identity.certificate);
    let udid = options.device_udid.as_deref().filter(|u| !u.is_empty());

    let profiles = signing
        .profiles
        .iter()
        .map(|p| parse_profile(p, udid))
        .collect::<Result<Vec<_>, _>>()?;
    if profiles.is_empty() {
        return Err(CoreError::internal("Add at least one .mobileprovision for this certificate."));
    }
    let usable: Vec<&Profile> = profiles.iter().filter(|p| p.certificates.iter().any(|c| *c == cert_der)).collect();
    if usable.is_empty() {
        return Err(CoreError::internal(format!(
            "None of the profiles were made for this certificate (serial {serial}). Use profiles from the same developer account and certificate."
        )));
    }
    let usable: Vec<&Profile> = usable.into_iter().filter(|p| p.info.kind != ProfileKind::AppStore).collect();
    if usable.is_empty() {
        return Err(CoreError::internal(
            "App Store distribution profiles can't install apps directly. Use a development, ad hoc or enterprise profile.",
        ));
    }

    let mut warnings = Vec::new();
    let main_id = bundle_id(app_dir)?;
    // Exact match first, then a wildcard that covers it, then any explicit profile (rename to it).
    let main_profile = usable
        .iter()
        .find(|p| !p.is_wildcard() && p.matches(&main_id))
        .or_else(|| usable.iter().find(|p| p.matches(&main_id)))
        .or_else(|| usable.iter().find(|p| !p.is_wildcard()))
        .copied()
        .ok_or_else(|| CoreError::internal("No profile fits this app."))?;

    let nested = {
        let mut out = Vec::new();
        crate::signing::nested_bundles(app_dir, &mut out);
        out
    };

    let final_main_id = if main_profile.matches(&main_id) {
        main_id.clone()
    } else {
        let new_id = main_profile.info.app_id.clone();
        warnings.push(format!("Bundle ID changed to {new_id} to match the profile \"{}\".", main_profile.info.name));
        new_id
    };
    if final_main_id != main_id {
        set_bundle_id(app_dir, &final_main_id)?;
        for dir in &nested {
            let id = bundle_id(dir)?;
            if let Some(rest) = id.strip_prefix(&main_id) {
                set_bundle_id(dir, &format!("{final_main_id}{rest}"))?;
            }
        }
    }

    if let Some(udid) = udid {
        if !main_profile.includes(udid) {
            return Err(CoreError::internal(format!(
                "The profile \"{}\" doesn't include this iPhone ({udid}). Add the device to the profile on the developer portal, download it again, and re-import it.",
                main_profile.info.name
            )));
        }
    } else {
        warnings.push("This iPhone's UDID is unknown (no pairing file), so Signer couldn't check that the profile includes it.".into());
    }

    let mut profiles_by_id: BTreeMap<String, Vec<u8>> = BTreeMap::new();
    let mut entitlements_by_id: BTreeMap<String, Dictionary> = BTreeMap::new();
    for dir in &nested {
        let id = bundle_id(dir)?;
        let name = dir.file_name().map(|n| n.to_string_lossy().to_string()).unwrap_or_default();
        let profile = usable
            .iter()
            .find(|p| !p.is_wildcard() && p.matches(&id))
            .or_else(|| usable.iter().find(|p| p.matches(&id)))
            .ok_or_else(|| {
                CoreError::internal(format!(
                    "No profile covers the extension {name} ({id}). Import a profile for it, or set App extensions to Remove."
                ))
            })?;
        profiles_by_id.insert(id.clone(), profile.raw.clone());
        entitlements_by_id.insert(id.clone(), entitlements_for(profile, &id));
    }

    let mut main_entitlements = entitlements_for(main_profile, &final_main_id);
    if options.strip_groups_icloud {
        isideload::sideload::sign::strip_groups_and_icloud(&mut main_entitlements);
        for ents in entitlements_by_id.values_mut() {
            isideload::sideload::sign::strip_groups_and_icloud(ents);
        }
    }
    let has = |key: &str| main_entitlements.contains_key(key);
    if options.increased_memory_limit && !has("com.apple.developer.kernel.increased-memory-limit") {
        warnings.push("The profile doesn't include Increased Memory Limit, so the app won't get it.".into());
    }
    if options.extended_virtual_addressing && !has("com.apple.developer.kernel.extended-virtual-addressing") {
        warnings.push("The profile doesn't include Extended Virtual Addressing, so the app won't get it.".into());
    }
    if main_entitlements.get("get-task-allow").and_then(Value::as_boolean) != Some(true) {
        warnings.push("This profile turns off debugging (get-task-allow), so JIT won't work for this app.".into());
    }
    for warning in &warnings {
        tracing::warn!("{warning}");
    }

    // Chain: anything the .p12 carried, then Apple's intermediate and root.
    let mut chain = identity.extra.clone();
    let self_issued = identity.certificate.tbs_certificate.issuer == identity.certificate.tbs_certificate.subject;
    if !self_issued && !chain.iter().any(|c| c.tbs_certificate.subject == identity.certificate.tbs_certificate.issuer) {
        let issuer = crate::certstatus::issuer_of(&identity.certificate, crate::certstatus::issuers_url(&identity.certificate))
            .await
            .map_err(|e| CoreError::internal(format!("Couldn't find the certificate's issuer: {e}")))?;
        chain.push(issuer);
    }
    if let Ok(root) = Certificate::from_der(isideload::sideload::cert_identity::APPLE_ROOT) {
        if !chain.contains(&root) {
            chain.push(root);
        }
    }

    let team_id = main_profile.info.team_id.clone();
    let main_raw = main_profile.raw.clone();
    let app_dir: PathBuf = app_dir.to_path_buf();
    let key = identity.key.clone();
    let certificate = identity.certificate.clone();
    tracing::info!(
        "Signing {final_main_id} with {} using profile \"{}\"",
        common_name(&certificate).unwrap_or_default(),
        main_profile.info.name
    );
    tokio::task::spawn_blocking(move || {
        let signer = RustCryptoCmsSigner::new(key, certificate, chain);
        let mut settings = BundleSigningSettings::new(&team_id, main_entitlements, Some(&signer));
        settings.embedded_mobileprovision = Some(&main_raw);
        settings.embedded_mobileprovisions_by_bundle_id =
            profiles_by_id.iter().map(|(id, raw)| (id.clone(), raw.as_slice())).collect();
        settings.entitlements_by_bundle_id = entitlements_by_id;
        sign_bundle(&app_dir, &settings).map_err(|e| CoreError::internal(format!("Signing failed: {e}")))
    })
    .await
    .map_err(|e| CoreError::internal(format!("Signing task failed: {e}")))??;

    Ok(warnings)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// SIGNER_TEST_APP=<unzipped .app> SIGNER_TEST_DIR=<dir with test.p12 + *.mobileprovision>
    /// cargo test -p signer-core certsign -- --ignored --nocapture
    #[test]
    #[ignore]
    fn signs_with_a_certificate() {
        let _ = rustls::crypto::ring::default_provider().install_default();
        let dir = PathBuf::from(std::env::var("SIGNER_TEST_DIR").unwrap());
        let app = PathBuf::from(std::env::var("SIGNER_TEST_APP").unwrap());
        let p12 = std::fs::read(dir.join("test.p12")).unwrap();
        println!("p12: {:?}", read_p12(p12.clone(), "secret".into()).map(|c| (c.common_name, c.team_id, c.serial_number)));
        println!("wrong password: {:?}", read_p12(p12.clone(), "nope".into()).err());
        let profiles: Vec<Vec<u8>> = std::fs::read_dir(&dir)
            .unwrap()
            .flatten()
            .filter(|e| e.path().extension().is_some_and(|x| x == "mobileprovision"))
            .map(|e| std::fs::read(e.path()).unwrap())
            .collect();
        for p in &profiles {
            let info = read_mobileprovision(p.clone(), Some("00008000-000A1B2C3D4E5F60".into())).unwrap();
            println!("profile: {} {:?} app_id={} includes={:?}", info.name, info.kind, info.app_id, info.includes_device);
        }
        let mut options = crate::signing::SignOptions::plain();
        options.device_udid = Some("00008000-000A1B2C3D4E5F60".into());
        options.increased_memory_limit = true;
        options.extended_virtual_addressing = true;
        let signing = CertificateSigning { p12, password: "secret".into(), profiles };
        let rt = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
        println!("result: {:?}", rt.block_on(sign_with_certificate(&app, &signing, &options)));
    }
}
