//! IPA inspection and signing.
//!
//! Layout for each signed app, under `<storage>/apps/<id>/`:
//!   original.ipa       the IPA as imported (kept for refreshing)
//!   Payload/<X>.app    the signed bundle (installed in the next step)
//!   signed.ipa         the signed bundle re-zipped, for sharing
//!   icon.png           app icon, if one was found

use std::fs::{self, File};
use std::io::Read;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use isideload::sideload::TeamSelection;
use isideload::sideload::builder::{ExtensionsBehavior, ExtensionsBehaviorSelection, MaxCertsBehavior};
use isideload::sideload::sideloader::Sideloader;
use isideload::util::callbacks::ExtensionsBehaviorCallbackBox;
use plist::{Dictionary, Value};
use zip::write::SimpleFileOptions;

use crate::auth::SESSION;
use crate::portal::{CertificateLimitHandler, MACHINE_NAME, cert_prompt, join, spawn, unix};
use crate::storage::ForeignStorage;
use crate::{CoreError, core};

/// Folders removed by "Remove extensions": app extensions, Watch apps, App Clips.
const EXTENSION_DIRS: [&str; 4] = ["PlugIns", "Extensions", "Watch", "AppClips"];

// ---------- types shared with Swift ----------

#[derive(Debug, Clone, uniffi::Record)]
pub struct IpaInfo {
    pub name: String,
    pub bundle_id: String,
    pub version: Option<String>,
    pub minimum_os: Option<String>,
    pub extension_count: u32,
    pub size_bytes: u64,
    /// May be Apple's "CgBI" PNG variant; UIImage decodes it.
    pub icon_png: Option<Vec<u8>>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct SignOptions {
    pub custom_bundle_id: Option<String>,
    pub custom_name: Option<String>,
    pub remove_extensions: bool,
    /// Adds the increased-memory-limit capability (needs a paid team).
    pub increased_memory_limit: bool,
    /// This device; registered on the team before signing so the profile
    /// includes it. None when the UDID isn't known yet.
    pub device_udid: Option<String>,
    pub device_name: Option<String>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct SignedApp {
    pub id: String,
    pub name: String,
    pub original_bundle_id: String,
    /// Bundle ID after signing (isideload appends the team ID).
    pub bundle_id: String,
    pub version: Option<String>,
    /// Folder name of the signed bundle inside `apps/<id>/Payload/`.
    pub app_dir_name: String,
    /// Unix seconds; when the provisioning profile expires.
    pub expires_at: i64,
    pub has_icon: bool,
}

/// Implemented in Swift; called from a background thread.
#[uniffi::export(with_foreign)]
pub trait SignProgress: Send + Sync {
    fn update(&self, fraction: f32, stage: String);
}

// ---------- Info.plist helpers ----------

fn read_plist(path: &Path) -> Result<Dictionary, CoreError> {
    Value::from_file(path)
        .ok()
        .and_then(Value::into_dictionary)
        .ok_or_else(|| CoreError::internal(format!("Can't read {}", path.display())))
}

fn write_plist(path: &Path, dict: &Dictionary) -> Result<(), CoreError> {
    Value::Dictionary(dict.clone())
        .to_file_binary(path)
        .map_err(|e| CoreError::internal(format!("Can't write {}: {e}", path.display())))
}

fn string(dict: &Dictionary, key: &str) -> Option<String> {
    dict.get(key).and_then(Value::as_string).map(str::to_string)
}

fn display_name(dict: &Dictionary) -> Option<String> {
    string(dict, "CFBundleDisplayName").or_else(|| string(dict, "CFBundleName"))
}

/// Icon base names from CFBundleIcons / CFBundleIcons~ipad / CFBundleIconFiles.
fn icon_names(info: &Dictionary) -> Vec<String> {
    let mut names = Vec::new();
    for key in ["CFBundleIcons", "CFBundleIcons~ipad"] {
        if let Some(files) = info
            .get(key)
            .and_then(Value::as_dictionary)
            .and_then(|d| d.get("CFBundlePrimaryIcon"))
            .and_then(Value::as_dictionary)
            .and_then(|d| d.get("CFBundleIconFiles"))
            .and_then(Value::as_array)
        {
            names.extend(files.iter().filter_map(Value::as_string).map(str::to_string));
        }
    }
    if let Some(files) = info.get("CFBundleIconFiles").and_then(Value::as_array) {
        names.extend(files.iter().filter_map(Value::as_string).map(str::to_string));
    }
    if names.is_empty() {
        names.push("AppIcon".into());
        names.push("Icon".into());
    }
    names
}

fn is_icon_file(file_name: &str, bases: &[String]) -> bool {
    file_name.ends_with(".png") && bases.iter().any(|b| file_name.starts_with(b.trim_end_matches(".png")))
}

// ---------- inspect ----------

/// Path of the main app inside an IPA, e.g. "Payload/Foo.app/".
fn main_app_prefix<R: Read + std::io::Seek>(zip: &zip::ZipArchive<R>) -> Option<String> {
    zip.file_names()
        .filter(|n| !n.starts_with("__MACOSX"))
        .filter_map(|n| {
            let mut parts = n.split('/');
            match (parts.next(), parts.next(), parts.next(), parts.next()) {
                (Some("Payload"), Some(app), Some("Info.plist"), None) if app.ends_with(".app") => {
                    Some(format!("Payload/{app}/"))
                }
                _ => None,
            }
        })
        .next()
}

fn read_entry<R: Read + std::io::Seek>(zip: &mut zip::ZipArchive<R>, name: &str) -> Option<Vec<u8>> {
    let mut file = zip.by_name(name).ok()?;
    let mut buf = Vec::with_capacity(file.size() as usize);
    file.read_to_end(&mut buf).ok()?;
    Some(buf)
}

/// Reads name, bundle ID, version and icon from an IPA without extracting it.
#[uniffi::export]
pub fn inspect_ipa(path: String) -> Result<IpaInfo, CoreError> {
    let size_bytes = fs::metadata(&path).map(|m| m.len()).unwrap_or(0);
    let file = File::open(&path).map_err(|e| CoreError::internal(format!("Can't open IPA: {e}")))?;
    let mut zip = zip::ZipArchive::new(file)
        .map_err(|_| CoreError::internal("That file isn't a valid IPA (not a zip archive)."))?;
    let prefix = main_app_prefix(&zip)
        .ok_or_else(|| CoreError::internal("That IPA has no Payload/<App>.app/Info.plist."))?;

    let info_bytes = read_entry(&mut zip, &format!("{prefix}Info.plist"))
        .ok_or_else(|| CoreError::internal("Can't read the app's Info.plist."))?;
    let info = Value::from_reader(std::io::Cursor::new(info_bytes))
        .ok()
        .and_then(Value::into_dictionary)
        .ok_or_else(|| CoreError::internal("The app's Info.plist is invalid."))?;

    let bundle_id = string(&info, "CFBundleIdentifier")
        .ok_or_else(|| CoreError::internal("The app has no bundle identifier."))?;
    let app_folder = prefix.trim_start_matches("Payload/").trim_end_matches('/');
    let name = display_name(&info).unwrap_or_else(|| app_folder.trim_end_matches(".app").to_string());

    let extension_count = zip
        .file_names()
        .filter(|n| {
            let rest = &n[n.find(&prefix).map(|i| i + prefix.len()).unwrap_or(n.len())..];
            let mut parts = rest.split('/');
            matches!(
                (parts.next(), parts.next(), parts.next(), parts.next()),
                (Some(dir), Some(ext), Some("Info.plist"), None)
                    if EXTENSION_DIRS.contains(&dir) && (ext.ends_with(".appex") || ext.ends_with(".app"))
            )
        })
        .count() as u32;

    let bases = icon_names(&info);
    let icon_name = zip
        .file_names()
        .filter(|n| n.starts_with(&prefix) && !n[prefix.len()..].contains('/'))
        .filter(|n| is_icon_file(&n[prefix.len()..], &bases))
        .map(str::to_string)
        .collect::<Vec<_>>()
        .into_iter()
        .max_by_key(|n| zip.by_name(n).map(|f| f.size()).unwrap_or(0));
    let icon_png = icon_name.and_then(|n| read_entry(&mut zip, &n));

    Ok(IpaInfo {
        name,
        bundle_id,
        version: string(&info, "CFBundleShortVersionString"),
        minimum_os: string(&info, "MinimumOSVersion"),
        extension_count,
        size_bytes,
        icon_png,
    })
}

// ---------- bundle edits before signing ----------

/// Every nested bundle (.appex / .app) under `dir`, any depth, skipping Frameworks.
fn nested_bundles(dir: &Path, out: &mut Vec<PathBuf>) {
    let Ok(entries) = fs::read_dir(dir) else { return };
    for entry in entries.flatten() {
        let path = entry.path();
        if !entry.file_type().map(|t| t.is_dir()).unwrap_or(false) {
            continue;
        }
        if path.file_name().is_some_and(|n| n == "Frameworks") {
            continue;
        }
        if path.extension().is_some_and(|e| e == "appex" || e == "app") && path.join("Info.plist").exists() {
            out.push(path.clone());
        }
        nested_bundles(&path, out);
    }
}

fn apply_options(app_dir: &Path, options: &SignOptions) -> Result<(), CoreError> {
    if options.remove_extensions {
        for dir in EXTENSION_DIRS {
            let path = app_dir.join(dir);
            if path.exists() {
                fs::remove_dir_all(&path).map_err(CoreError::internal)?;
                tracing::info!("Removed {dir}");
            }
        }
    }

    let info_path = app_dir.join("Info.plist");
    let mut info = read_plist(&info_path)?;
    let old_id = string(&info, "CFBundleIdentifier").unwrap_or_default();

    if let Some(name) = options.custom_name.as_deref().map(str::trim).filter(|n| !n.is_empty()) {
        info.insert("CFBundleDisplayName".into(), Value::String(name.to_string()));
        tracing::info!("Display name set to {name}");
    }

    let new_id = options.custom_bundle_id.as_deref().map(str::trim).filter(|id| !id.is_empty());
    if let Some(new_id) = new_id {
        info.insert("CFBundleIdentifier".into(), Value::String(new_id.to_string()));
        // Keep extension IDs prefixed by the main app's ID, as iOS requires.
        let mut bundles = Vec::new();
        nested_bundles(app_dir, &mut bundles);
        for bundle in bundles {
            let path = bundle.join("Info.plist");
            let mut nested = read_plist(&path)?;
            let mut changed = false;
            for key in ["CFBundleIdentifier", "WKCompanionAppBundleIdentifier"] {
                if let Some(id) = string(&nested, key)
                    && let Some(rest) = id.strip_prefix(&old_id)
                {
                    nested.insert(key.into(), Value::String(format!("{new_id}{rest}")));
                    changed = true;
                }
            }
            if changed {
                write_plist(&path, &nested)?;
            }
        }
        tracing::info!("Bundle ID changed from {old_id} to {new_id}");
    }

    write_plist(&info_path, &info)
}

// ---------- zip helpers ----------

fn extract(ipa: &Path, dest: &Path) -> Result<(), CoreError> {
    let file = File::open(ipa).map_err(CoreError::internal)?;
    let mut zip = zip::ZipArchive::new(file)
        .map_err(|_| CoreError::internal("That file isn't a valid IPA (not a zip archive)."))?;
    zip.extract(dest).map_err(|e| CoreError::internal(format!("Failed to extract IPA: {e}")))
}

fn zip_dir(zip: &mut zip::ZipWriter<File>, root: &Path, dir: &Path) -> zip::result::ZipResult<()> {
    let mut entries: Vec<_> = fs::read_dir(dir)?.flatten().collect();
    entries.sort_by_key(|e| e.file_name());
    for entry in entries {
        let path = entry.path();
        let name = path.strip_prefix(root).unwrap_or(&path).to_string_lossy().to_string();
        let meta = fs::symlink_metadata(&path)?;
        let mode = meta.permissions().mode();
        if meta.file_type().is_symlink() {
            let target = fs::read_link(&path)?;
            zip.add_symlink(name, target.to_string_lossy(), SimpleFileOptions::default())?;
        } else if meta.is_dir() {
            zip.add_directory(format!("{name}/"), SimpleFileOptions::default().unix_permissions(mode))?;
            zip_dir(zip, root, &path)?;
        } else {
            let options = SimpleFileOptions::default()
                .compression_method(zip::CompressionMethod::Deflated)
                .unix_permissions(mode)
                .large_file(meta.len() >= u32::MAX as u64);
            zip.start_file(name, options)?;
            std::io::copy(&mut File::open(&path)?, zip)?;
        }
    }
    Ok(())
}

fn package_ipa(app_root: &Path, out: &Path) -> Result<(), CoreError> {
    let write = || -> zip::result::ZipResult<()> {
        let mut zip = zip::ZipWriter::new(File::create(out)?);
        zip.add_directory("Payload/", SimpleFileOptions::default())?;
        zip_dir(&mut zip, app_root, &app_root.join("Payload"))?;
        zip.finish()?;
        Ok(())
    };
    write().map_err(|e| CoreError::internal(format!("Failed to package signed IPA: {e}")))
}

/// Pulls ExpirationDate out of a CMS-wrapped .mobileprovision.
fn profile_expiry(profile: &[u8]) -> Option<i64> {
    let start = profile.windows(5).position(|w| w == b"<?xml")?;
    let end = profile.windows(8).rposition(|w| w == b"</plist>")? + 8;
    let dict = Value::from_reader_xml(&profile[start..end]).ok()?.into_dictionary()?;
    dict.get("ExpirationDate").and_then(Value::as_date).map(|d| unix(d.into()))
}

fn find_app_dir(payload: &Path) -> Result<PathBuf, CoreError> {
    fs::read_dir(payload)
        .map_err(|_| CoreError::internal("The IPA has no Payload folder."))?
        .flatten()
        .map(|e| e.path())
        .find(|p| p.extension().is_some_and(|e| e == "app") && p.is_dir())
        .ok_or_else(|| CoreError::internal("The IPA has no .app inside Payload."))
}

async fn blocking<T: Send + 'static>(
    f: impl FnOnce() -> Result<T, CoreError> + Send + 'static,
) -> Result<T, CoreError> {
    tokio::task::spawn_blocking(f)
        .await
        .map_err(|e| CoreError::internal(format!("background task failed: {e}")))?
}

// ---------- sign ----------

/// Signs an IPA with this app's certificate and a profile for the team.
/// Registers App IDs (one per extension unless removed) and app groups.
#[uniffi::export]
pub async fn sign_ipa(
    id: String,
    ipa_path: String,
    team_id: String,
    options: SignOptions,
    progress: Arc<dyn SignProgress>,
    cert_handler: Arc<dyn CertificateLimitHandler>,
) -> Result<SignedApp, CoreError> {
    join(spawn(async move {
        let core = core()?;
        let app_root = core.storage_dir.join("apps").join(&id);
        let result = sign_inner(&app_root, &id, &ipa_path, &team_id, &options, progress, cert_handler).await;
        if result.is_err() {
            let _ = fs::remove_dir_all(&app_root);
        }
        result
    })?)
    .await
}

async fn sign_inner(
    app_root: &Path,
    id: &str,
    ipa_path: &str,
    team_id: &str,
    options: &SignOptions,
    progress: Arc<dyn SignProgress>,
    cert_handler: Arc<dyn CertificateLimitHandler>,
) -> Result<SignedApp, CoreError> {
    progress.update(0.0, "Preparing".into());
    {
        let app_root = app_root.to_path_buf();
        let ipa = PathBuf::from(ipa_path);
        blocking(move || {
            let _ = fs::remove_dir_all(&app_root);
            fs::create_dir_all(&app_root).map_err(CoreError::internal)?;
            let original = app_root.join("original.ipa");
            fs::copy(&ipa, &original).map_err(|e| CoreError::internal(format!("Can't copy IPA: {e}")))?;
            extract(&original, &app_root)
        })
        .await?;
    }

    let app_dir = find_app_dir(&app_root.join("Payload"))?;
    let original_info = read_plist(&app_dir.join("Info.plist"))?;
    let original_bundle_id = string(&original_info, "CFBundleIdentifier").unwrap_or_default();
    apply_options(&app_dir, options)?;

    // Icon, saved before signing so it survives whatever the signer does.
    let bases = icon_names(&original_info);
    let icon = fs::read_dir(&app_dir)
        .ok()
        .into_iter()
        .flat_map(|it| it.flatten())
        .map(|e| e.path())
        .filter(|p| p.file_name().and_then(|n| n.to_str()).is_some_and(|n| is_icon_file(n, &bases)))
        .max_by_key(|p| fs::metadata(p).map(|m| m.len()).unwrap_or(0));
    let has_icon = icon.is_some_and(|p| fs::copy(p, app_root.join("icon.png")).is_ok());

    // Developer session + team from the signed-in account.
    let (dev, team, email) = {
        let guard = SESSION.lock().await;
        let session = guard.as_ref().ok_or(CoreError::NotSignedIn)?;
        (session.dev.clone(), session.team(team_id)?, session.info.email.clone())
    };

    let mut dev = dev;
    if let Some(udid) = options.device_udid.as_deref().filter(|u| !u.is_empty()) {
        progress.update(0.01, "Registering this device".into());
        use isideload::dev::developer_session::DevicesApi;
        let name = options.device_name.clone().unwrap_or_else(|| "iPhone".into());
        dev.ensure_device_registered(&team, &name, udid, None).await.map_err(CoreError::auth)?;
    } else {
        tracing::warn!("Device UDID unknown; signing without registering it (import a pairing file first)");
    }

    let mut sideloader = Sideloader::<_, ExtensionsBehaviorCallbackBox>::new(
        dev,
        email,
        TeamSelection::First,
        MaxCertsBehavior::Prompt(cert_prompt(cert_handler)),
        MACHINE_NAME.to_string(),
        Box::new(ForeignStorage(core()?.secure_store.clone())),
        ExtensionsBehaviorSelection::Fixed(ExtensionsBehavior::RegisterAll),
        false,
    );

    let stage = |f: f32| match f {
        f if f < 0.1 => "Getting certificate",
        f if f < 0.2 => "Registering App IDs",
        f if f < 0.3 => "Downloading profiles",
        _ => "Signing",
    };
    let cb_progress = progress.clone();
    let callback = move |f: f32| {
        // Signing is the first 85% of the work; packaging is the rest.
        cb_progress.update(f * 0.85, stage(f).to_string());
        std::future::ready(())
    };

    progress.update(0.02, "Getting certificate".into());
    let (signed_dir, special) = sideloader
        .sign_app(app_dir.clone(), Some(team), options.increased_memory_limit, Some(callback), None, None)
        .await
        .map_err(CoreError::auth)?;
    if let Some(special) = special {
        tracing::warn!("{special:?} detected: it may need a pairing file injected, which isn't supported yet");
    }

    progress.update(0.88, "Packaging".into());
    {
        let app_root = app_root.to_path_buf();
        blocking(move || package_ipa(&app_root, &app_root.join("signed.ipa"))).await?;
    }

    let signed_info = read_plist(&signed_dir.join("Info.plist"))?;
    let expires_at = fs::read(signed_dir.join("embedded.mobileprovision"))
        .ok()
        .and_then(|p| profile_expiry(&p))
        .unwrap_or(0);

    let app = SignedApp {
        id: id.to_string(),
        name: display_name(&signed_info).unwrap_or_else(|| original_bundle_id.clone()),
        original_bundle_id,
        bundle_id: string(&signed_info, "CFBundleIdentifier").unwrap_or_default(),
        version: string(&signed_info, "CFBundleShortVersionString"),
        app_dir_name: signed_dir.file_name().map(|n| n.to_string_lossy().to_string()).unwrap_or_default(),
        expires_at,
        has_icon,
    };
    progress.update(1.0, "Done".into());
    tracing::info!("Signed {} as {}", app.name, app.bundle_id);
    Ok(app)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn icon_matching() {
        let bases = vec!["AppIcon60x60".to_string()];
        assert!(is_icon_file("AppIcon60x60@3x.png", &bases));
        assert!(!is_icon_file("Other.png", &bases));
        assert!(!is_icon_file("AppIcon60x60.car", &bases));
    }

    #[test]
    fn reads_profile_expiry() {
        let xml = br#"<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>ExpirationDate</key><date>2027-01-01T00:00:00Z</date></dict></plist>"#;
        let mut wrapped = b"\x30\x82junk-cms-header".to_vec();
        wrapped.extend_from_slice(xml);
        wrapped.extend_from_slice(b"trailing-signature-bytes");
        assert_eq!(profile_expiry(&wrapped), Some(1798761600));
    }

    /// Real-IPA check of extract → options → repackage (no signing).
    /// SIGNER_TEST_IPA=/path/app.ipa cargo test -p signer-core --lib -- --ignored
    #[test]
    #[ignore]
    fn prepare_real_ipa() {
        let ipa = std::env::var("SIGNER_TEST_IPA").expect("set SIGNER_TEST_IPA");
        let root = std::env::temp_dir().join("signer-prepare-test");
        let _ = fs::remove_dir_all(&root);
        fs::create_dir_all(&root).unwrap();
        extract(Path::new(&ipa), &root).unwrap();
        let app = find_app_dir(&root.join("Payload")).unwrap();
        let old_id = string(&read_plist(&app.join("Info.plist")).unwrap(), "CFBundleIdentifier").unwrap();

        let options = SignOptions {
            custom_bundle_id: Some("com.example.renamed".into()),
            custom_name: Some("Renamed".into()),
            remove_extensions: false,
            increased_memory_limit: false,
            device_udid: None,
            device_name: None,
        };
        apply_options(&app, &options).unwrap();

        let info = read_plist(&app.join("Info.plist")).unwrap();
        assert_eq!(string(&info, "CFBundleIdentifier").as_deref(), Some("com.example.renamed"));
        assert_eq!(string(&info, "CFBundleDisplayName").as_deref(), Some("Renamed"));
        let mut nested = Vec::new();
        nested_bundles(&app, &mut nested);
        for bundle in &nested {
            let id = string(&read_plist(&bundle.join("Info.plist")).unwrap(), "CFBundleIdentifier").unwrap();
            println!("nested {} -> {id}", bundle.file_name().unwrap().to_string_lossy());
            assert!(!id.starts_with(&old_id) || old_id.starts_with("com.example.renamed"), "{id} not rewritten");
        }

        let out = root.join("out.ipa");
        package_ipa(&root, &out).unwrap();
        let info = inspect_ipa(out.display().to_string()).unwrap();
        println!("repackaged: {} {} ext={}", info.name, info.bundle_id, info.extension_count);
        assert_eq!(info.bundle_id, "com.example.renamed");

        apply_options(&app, &SignOptions { remove_extensions: true, custom_bundle_id: None, custom_name: None, increased_memory_limit: false, device_udid: None, device_name: None }).unwrap();
        let mut left = Vec::new();
        nested_bundles(&app, &mut left);
        assert!(left.is_empty(), "extensions left: {left:?}");
        let _ = fs::remove_dir_all(&root);
    }
}
