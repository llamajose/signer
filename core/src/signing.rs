//! IPA inspection and signing.
//!
//! Layout for each signed app, under `<storage>/apps/<id>/`:
//!   original.ipa       the IPA as imported (kept for refreshing)
//!   Payload/<X>.app    the signed bundle; removed after installing and
//!                      unpacked again from signed.ipa when needed
//!   signed.ipa         the signed bundle re-zipped, for sharing and reinstalling
//!   embedded.mobileprovision  copy of the signed app's profile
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
    /// Entitlements embedded in the app's and its extensions' signatures
    /// (empty for unsigned apps). Used to turn on matching capabilities.
    pub requested_entitlements: Vec<String>,
    /// Extensions, Watch apps and App Clips inside the app.
    pub extensions: Vec<ExtensionInfo>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct ExtensionInfo {
    /// Relative to the .app, e.g. "PlugIns/Share.appex" or "Watch/App.app".
    pub path: String,
    pub name: String,
    pub bundle_id: Option<String>,
    /// "Share", "Widget", "Watch app", … (from NSExtensionPointIdentifier).
    pub kind: String,
}

/// One generated icon PNG, e.g. "SignerIcon60x60@3x.png" or
/// "SignerIcon76x76@2x~ipad.png".
#[derive(Debug, Clone, uniffi::Record)]
pub struct IconImage {
    pub file_name: String,
    pub png: Vec<u8>,
}

#[derive(Debug, Clone, uniffi::Enum)]
pub enum PlistValue {
    Text { value: String },
    Boolean { value: bool },
    Integer { value: i64 },
    Real { value: f64 },
    Remove,
}

/// A raw change to the main app's Info.plist (top-level key).
#[derive(Debug, Clone, uniffi::Record)]
pub struct PlistEdit {
    pub key: String,
    pub value: PlistValue,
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
    pub custom_version: Option<String>,
    pub custom_build: Option<String>,
    /// Replaces the app icon when not empty.
    pub icon_images: Vec<IconImage>,
    /// Shows the app's Documents folder in Files.
    pub file_sharing: bool,
    /// Removes device-family / model / capability restrictions.
    pub allow_all_devices: bool,
    pub minimum_os: Option<String>,
    /// 120 Hz on ProMotion iPhones.
    pub promotion: bool,
    pub game_mode: bool,
    /// Needs a paid team; adds the capability to the App ID.
    pub extended_virtual_addressing: bool,
    pub plist_edits: Vec<PlistEdit>,
    /// .dylib / .deb / .zip files or .framework folders to inject.
    pub tweak_paths: Vec<String>,
    /// Keep extensions but sign them with the main app's App ID and profile
    /// instead of registering one App ID per extension (saves free-account
    /// App IDs; extensions that need their own entitlements may not work).
    pub share_main_app_id: bool,
    /// Keep the bundle ID exactly instead of adding `.<team ID>`, so the app
    /// replaces an install that already uses that ID (e.g. one built in Xcode).
    /// The App ID must not belong to another developer team.
    pub exact_bundle_id: bool,
    /// Keep the bundle ID in the app unchanged but register the App ID with
    /// `.<team ID>` added (how some other tools sign). Lets Signer upgrade an
    /// install signed that way. Ignored when `exact_bundle_id` is set.
    pub keep_info_bundle_id: bool,
    /// Sign with this .p12 + profiles instead of the Apple ID (no Apple servers).
    pub certificate: Option<crate::certsign::CertificateSigning>,
    /// Deletes the Watch folder (a Watch app without a profile blocks signing).
    pub remove_watch_app: bool,
    /// Extensions to delete, as `ExtensionInfo::path`.
    pub removed_extensions: Vec<String>,
    /// No App Group, no App Group / iCloud entitlements.
    pub strip_groups_icloud: bool,
    /// All four orientations on iPhone and iPad.
    pub unlock_orientations: bool,
    /// "Light" or "Dark" forces that appearance.
    pub appearance: Option<String>,
    /// Keeps the pre-iOS 26 look (UIDesignRequiresCompatibility).
    pub disable_liquid_glass: bool,
    pub name_prefix: Option<String>,
    pub name_suffix: Option<String>,
}

impl SignOptions {
    #[cfg(test)]
    pub(crate) fn plain() -> Self {
        SignOptions {
            custom_bundle_id: None,
            custom_name: None,
            remove_extensions: false,
            increased_memory_limit: false,
            device_udid: None,
            device_name: None,
            custom_version: None,
            custom_build: None,
            icon_images: Vec::new(),
            file_sharing: false,
            allow_all_devices: false,
            minimum_os: None,
            promotion: false,
            game_mode: false,
            extended_virtual_addressing: false,
            plist_edits: Vec::new(),
            tweak_paths: Vec::new(),
            share_main_app_id: false,
            exact_bundle_id: false,
            keep_info_bundle_id: false,
            certificate: None,
            remove_watch_app: false,
            removed_extensions: Vec::new(),
            strip_groups_icloud: false,
            unlock_orientations: false,
            appearance: None,
            disable_liquid_glass: false,
            name_prefix: None,
            name_suffix: None,
        }
    }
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
    /// Things the user should know (e.g. a capability the profile lacks).
    pub warnings: Vec<String>,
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

    let nested_plists = zip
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
        .map(str::to_string)
        .collect::<Vec<_>>();
    let extension_count = nested_plists.len() as u32;
    let mut extensions = Vec::new();
    for plist_name in &nested_plists {
        let Some(dict) = read_entry(&mut zip, plist_name)
            .and_then(|b| Value::from_reader(std::io::Cursor::new(b)).ok())
            .and_then(Value::into_dictionary)
        else {
            continue;
        };
        let path = plist_name[prefix.len()..].trim_end_matches("/Info.plist").to_string();
        let dir = path.split('/').next().unwrap_or("");
        let point = dict
            .get("NSExtension")
            .and_then(Value::as_dictionary)
            .and_then(|e| string(e, "NSExtensionPointIdentifier"))
            .or_else(|| {
                dict.get("EXAppExtensionAttributes")
                    .and_then(Value::as_dictionary)
                    .and_then(|e| string(e, "EXExtensionPointIdentifier"))
            });
        let kind = match dir {
            "Watch" => "Watch app".to_string(),
            "AppClips" => "App Clip".to_string(),
            _ => point.as_deref().map(extension_kind).unwrap_or_else(|| "Extension".to_string()),
        };
        let file = path.rsplit('/').next().unwrap_or(&path);
        extensions.push(ExtensionInfo {
            name: display_name(&dict).unwrap_or_else(|| file.rsplit_once('.').map(|(n, _)| n).unwrap_or(file).to_string()),
            bundle_id: string(&dict, "CFBundleIdentifier"),
            kind,
            path,
        });
    }

    // Executables to scan: the app's own, then each extension's.
    let main_exec = string(&info, "CFBundleExecutable")
        .unwrap_or_else(|| app_folder.trim_end_matches(".app").to_string());
    let mut executables = vec![format!("{prefix}{main_exec}")];
    for plist_name in &nested_plists {
        let exec = read_entry(&mut zip, plist_name)
            .and_then(|b| Value::from_reader(std::io::Cursor::new(b)).ok())
            .and_then(Value::into_dictionary)
            .and_then(|d| string(&d, "CFBundleExecutable"));
        if let Some(exec) = exec {
            executables.push(format!("{}{exec}", plist_name.trim_end_matches("Info.plist")));
        }
    }
    let mut requested = std::collections::BTreeSet::new();
    for exec in &executables {
        if let Ok(entry) = zip.by_name(exec)
            && let Some(keys) = crate::macho::embedded_entitlements(std::io::BufReader::new(entry))
        {
            requested.extend(keys);
        }
    }
    let requested_entitlements: Vec<String> = requested.into_iter().collect();
    if !requested_entitlements.is_empty() {
        tracing::info!("{name} asks for: {}", requested_entitlements.join(", "));
    }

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
        requested_entitlements,
        extensions,
    })
}

/// "com.apple.widgetkit-extension" → "Widget".
fn extension_kind(point: &str) -> String {
    let known = [
        ("widgetkit", "Widget"),
        ("share-services", "Share"),
        ("ui-services", "Action"),
        ("keyboard-service", "Keyboard"),
        ("usernotifications.content", "Notification Content"),
        ("usernotifications.service", "Notification Service"),
        ("intents-ui", "Siri UI"),
        ("intents", "Siri"),
        ("appintents", "App Intents"),
        ("fileprovider", "File Provider"),
        ("broadcast", "Screen Broadcast"),
        ("callkit", "Call Directory"),
        ("Safari", "Safari"),
        ("networkextension", "Network"),
        ("message-payload-provider", "iMessage"),
        ("photo-editing", "Photo Editing"),
        ("spotlight", "Spotlight"),
        ("watchkit", "Watch"),
    ];
    known
        .iter()
        .find(|(key, _)| point.contains(key))
        .map(|(_, name)| name.to_string())
        .unwrap_or_else(|| point.rsplit('.').next().unwrap_or(point).replace('-', " "))
}

// ---------- bundle edits before signing ----------

/// Every nested bundle (.appex / .app) under `dir`, any depth, skipping Frameworks.
pub(crate) fn nested_bundles(dir: &Path, out: &mut Vec<PathBuf>) {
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

    if options.remove_watch_app {
        let watch = app_dir.join("Watch");
        if watch.exists() {
            fs::remove_dir_all(&watch).map_err(CoreError::internal)?;
            tracing::info!("Removed the Watch app");
        }
    }
    for relative in &options.removed_extensions {
        // Only paths inside the app's extension folders.
        let first = relative.split('/').next().unwrap_or("");
        if relative.contains("..") || !EXTENSION_DIRS.contains(&first) {
            continue;
        }
        let path = app_dir.join(relative);
        if path.exists() {
            fs::remove_dir_all(&path).map_err(CoreError::internal)?;
            tracing::info!("Removed {relative}");
        }
    }

    let info_path = app_dir.join("Info.plist");
    let mut info = read_plist(&info_path)?;
    let old_id = string(&info, "CFBundleIdentifier").unwrap_or_default();

    let base_name = options
        .custom_name
        .as_deref()
        .map(str::trim)
        .filter(|n| !n.is_empty())
        .map(str::to_string);
    let prefix = options.name_prefix.as_deref().unwrap_or("");
    let suffix = options.name_suffix.as_deref().unwrap_or("");
    if base_name.is_some() || !prefix.is_empty() || !suffix.is_empty() {
        let base = base_name.or_else(|| display_name(&info)).unwrap_or_default();
        let name = format!("{prefix}{base}{suffix}");
        info.insert("CFBundleDisplayName".into(), Value::String(name.clone()));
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

    apply_info_changes(app_dir, &mut info, options)?;
    write_plist(&info_path, &info)
}

/// "15.0" < "16" < "16.1" (missing parts count as 0).
fn version_less(a: &str, b: &str) -> bool {
    let parse = |v: &str| v.split('.').map(|p| p.trim().parse::<u32>().unwrap_or(0)).collect::<Vec<_>>();
    let (mut x, mut y) = (parse(a), parse(b));
    let n = x.len().max(y.len());
    x.resize(n, 0);
    y.resize(n, 0);
    x < y
}

fn icon_base(file_name: &str) -> String {
    let stem = file_name.trim_end_matches(".png");
    let stem = stem.split('@').next().unwrap_or(stem);
    stem.trim_end_matches("~ipad").to_string()
}

fn apply_icons(app_dir: &Path, info: &mut Dictionary, icons: &[IconImage]) -> Result<(), CoreError> {
    let mut iphone: Vec<String> = Vec::new();
    let mut ipad: Vec<String> = Vec::new();
    for icon in icons {
        let name = Path::new(&icon.file_name)
            .file_name()
            .map(|n| n.to_string_lossy().to_string())
            .filter(|n| n.ends_with(".png"))
            .ok_or_else(|| CoreError::internal(format!("Bad icon file name {}", icon.file_name)))?;
        fs::write(app_dir.join(&name), &icon.png).map_err(CoreError::internal)?;
        let base = icon_base(&name);
        if !name.contains("~ipad") && !iphone.contains(&base) {
            iphone.push(base.clone());
        }
        if !ipad.contains(&base) {
            ipad.push(base);
        }
    }
    let files = |bases: &[String]| Value::Array(bases.iter().cloned().map(Value::String).collect());
    // Without CFBundleIconName, iOS uses these loose PNGs instead of Assets.car.
    info.remove("CFBundleIconName");
    info.insert("CFBundleIconFiles".into(), files(&iphone));
    for (key, bases) in [("CFBundleIcons", &iphone), ("CFBundleIcons~ipad", &ipad)] {
        let mut icons_dict = info.get(key).and_then(Value::as_dictionary).cloned().unwrap_or_default();
        let mut primary = Dictionary::new();
        primary.insert("CFBundleIconFiles".into(), files(bases));
        primary.insert("UIPrerenderedIcon".into(), Value::Boolean(false));
        icons_dict.insert("CFBundlePrimaryIcon".into(), Value::Dictionary(primary));
        info.insert(key.into(), Value::Dictionary(icons_dict));
    }
    tracing::info!("Custom icon applied ({} files)", icons.len());
    Ok(())
}

fn apply_info_changes(app_dir: &Path, info: &mut Dictionary, o: &SignOptions) -> Result<(), CoreError> {
    let set = |info: &mut Dictionary, key: &str, value: Value| {
        info.insert(key.into(), value);
    };
    if let Some(v) = o.custom_version.as_deref().map(str::trim).filter(|v| !v.is_empty()) {
        set(info, "CFBundleShortVersionString", Value::String(v.into()));
    }
    if let Some(v) = o.custom_build.as_deref().map(str::trim).filter(|v| !v.is_empty()) {
        set(info, "CFBundleVersion", Value::String(v.into()));
    }
    if !o.icon_images.is_empty() {
        apply_icons(app_dir, info, &o.icon_images)?;
    }
    if o.file_sharing {
        set(info, "UIFileSharingEnabled", Value::Boolean(true));
        set(info, "LSSupportsOpeningDocumentsInPlace", Value::Boolean(true));
    }
    if o.allow_all_devices {
        info.remove("UISupportedDevices");
        info.remove("UIRequiredDeviceCapabilities");
        set(info, "UIDeviceFamily", Value::Array(vec![Value::Integer(1.into()), Value::Integer(2.into())]));
    }
    if o.promotion {
        set(info, "CADisableMinimumFrameDurationOnPhone", Value::Boolean(true));
    }
    if o.unlock_orientations {
        let all = Value::Array(
            ["UIInterfaceOrientationPortrait", "UIInterfaceOrientationPortraitUpsideDown",
             "UIInterfaceOrientationLandscapeLeft", "UIInterfaceOrientationLandscapeRight"]
                .iter()
                .map(|o| Value::String(o.to_string()))
                .collect(),
        );
        set(info, "UISupportedInterfaceOrientations", all.clone());
        set(info, "UISupportedInterfaceOrientations~ipad", all);
        info.remove("UIRequiresFullScreen");
        info.remove("UIRequiresFullScreen~ipad");
    }
    if let Some(style) = o.appearance.as_deref().filter(|s| *s == "Light" || *s == "Dark") {
        set(info, "UIUserInterfaceStyle", Value::String(style.into()));
    }
    if o.disable_liquid_glass {
        set(info, "UIDesignRequiresCompatibility", Value::Boolean(true));
    }
    if o.game_mode {
        set(info, "GCSupportsGameMode", Value::Boolean(true));
        set(info, "LSApplicationCategoryType", Value::String("public.app-category.games".into()));
    }
    if let Some(min) = o.minimum_os.as_deref().map(str::trim).filter(|v| !v.is_empty()) {
        set(info, "MinimumOSVersion", Value::String(min.into()));
        // Extensions can't require a newer iOS than the app.
        let mut bundles = Vec::new();
        nested_bundles(app_dir, &mut bundles);
        for bundle in bundles {
            let path = bundle.join("Info.plist");
            let mut nested = read_plist(&path)?;
            if string(&nested, "MinimumOSVersion").is_some_and(|v| version_less(min, &v)) {
                nested.insert("MinimumOSVersion".into(), Value::String(min.into()));
                write_plist(&path, &nested)?;
            }
        }
    }
    for edit in &o.plist_edits {
        let key = edit.key.trim();
        if key.is_empty() {
            continue;
        }
        match &edit.value {
            PlistValue::Remove => {
                info.remove(key);
            }
            PlistValue::Text { value } => set(info, key, Value::String(value.clone())),
            PlistValue::Boolean { value } => set(info, key, Value::Boolean(*value)),
            PlistValue::Integer { value } => set(info, key, Value::Integer((*value).into())),
            PlistValue::Real { value } => set(info, key, Value::Real(*value)),
        }
        tracing::info!("Info.plist: {key} edited");
    }
    Ok(())
}

fn copy_tree(from: &Path, to: &Path) -> std::io::Result<()> {
    if from.is_dir() {
        fs::create_dir_all(to)?;
        for entry in fs::read_dir(from)?.flatten() {
            copy_tree(&entry.path(), &to.join(entry.file_name()))?;
        }
        Ok(())
    } else {
        fs::copy(from, to).map(|_| ())
    }
}

/// Copies tweak inputs into `apps/<id>/tweaks/` (kept for refreshing) and
/// returns the copies.
fn keep_tweaks(app_root: &Path, inputs: &[String]) -> Result<Vec<PathBuf>, CoreError> {
    let dir = app_root.join("tweaks");
    let mut kept = Vec::new();
    for input in inputs {
        let from = PathBuf::from(input);
        let name = from
            .file_name()
            .ok_or_else(|| CoreError::internal(format!("Bad tweak path {input}")))?;
        let to = dir.join(name);
        if from != to {
            fs::create_dir_all(&dir).map_err(CoreError::internal)?;
            copy_tree(&from, &to).map_err(|e| CoreError::internal(format!("Can't copy tweak {input}: {e}")))?;
        }
        kept.push(to);
    }
    Ok(kept)
}

// ---------- extended virtual addressing ----------

/// Creates the main App ID if needed and turns on Extended Virtual Addressing
/// (paid teams). isideload then reuses the App ID and its new profile carries
/// the entitlement.
async fn enable_extended_va(
    dev: &mut isideload::dev::developer_session::DeveloperSession,
    team: &isideload::dev::developer_session::DeveloperTeam,
    identifier: &str,
    name: &str,
) -> Result<(), CoreError> {
    use isideload::dev::developer_session::AppIdsApi;
    let list = dev.list_app_ids(team, None).await.map_err(CoreError::auth)?;
    let app_id = match list.app_ids.into_iter().find(|a| a.identifier == identifier) {
        Some(existing) => existing,
        None => dev.add_app_id(team, name, identifier, None).await.map_err(CoreError::auth)?,
    };
    let mut headers = dev.get_headers().await.map_err(CoreError::auth)?;
    headers.insert("Content-Type", http::HeaderValue::from_static("application/vnd.api+json"));
    headers.insert("Accept", http::HeaderValue::from_static("application/vnd.api+json"));
    let body = serde_json::json!({
        "data": {
            "type": "bundleIds",
            "id": app_id.app_id_id,
            "attributes": {
                "hasExclusiveManagedCapabilities": false,
                "teamId": team.team_id,
                "bundleType": "bundle",
                "identifier": app_id.identifier,
                "seedId": team.team_id,
                "name": app_id.name,
            },
            "relationships": {
                "bundleIdCapabilities": {
                    "data": [{
                        "type": "bundleIdCapabilities",
                        "attributes": { "settings": [], "enabled": true },
                        "relationships": {
                            "capability": { "data": { "id": "EXTENDED_VIRTUAL_ADDRESSING", "type": "capabilities" } }
                        }
                    }]
                }
            }
        }
    });
    let url = format!("https://developerservices2.apple.com/services/v1/bundleIds/{}", app_id.app_id_id);
    let response = dev
        .get_grandslam_client()
        .patch(&url)
        .map_err(CoreError::auth)?
        .headers(headers)
        .body(body.to_string())
        .send()
        .await
        .map_err(|e| CoreError::internal(format!("Extended virtual addressing request failed: {e}")))?;
    let status = response.status();
    if !status.is_success() {
        let text = response.text().await.unwrap_or_default();
        tracing::error!("Extended virtual addressing refused ({status}): {text}");
        return Err(CoreError::Auth {
            message: format!(
                "Apple refused Extended Virtual Addressing ({status}). It needs a paid Apple Developer Program account."
            ),
        });
    }
    tracing::info!("Extended Virtual Addressing enabled on {identifier}");
    Ok(())
}

// ---------- zip helpers ----------

fn extract(ipa: &Path, dest: &Path) -> Result<(), CoreError> {
    let file = File::open(ipa).map_err(CoreError::internal)?;
    let mut zip = zip::ZipArchive::new(file)
        .map_err(|_| CoreError::internal("That file isn't a valid IPA (not a zip archive)."))?;
    zip.extract(dest).map_err(|e| CoreError::internal(format!("Failed to extract IPA: {e}")))
}

enum ZipEntry {
    Dir(String, u32),
    Link(String, String),
    File(String, PathBuf, u32, u64),
}

/// Everything under `dir`, parents before children, names relative to `root`.
fn zip_entries(root: &Path, dir: &Path, out: &mut Vec<ZipEntry>) -> std::io::Result<()> {
    let mut entries: Vec<_> = fs::read_dir(dir)?.flatten().collect();
    entries.sort_by_key(|e| e.file_name());
    for entry in entries {
        let path = entry.path();
        let name = path.strip_prefix(root).unwrap_or(&path).to_string_lossy().to_string();
        let meta = fs::symlink_metadata(&path)?;
        let mode = meta.permissions().mode();
        if meta.file_type().is_symlink() {
            out.push(ZipEntry::Link(name, fs::read_link(&path)?.to_string_lossy().to_string()));
        } else if meta.is_dir() {
            out.push(ZipEntry::Dir(format!("{name}/"), mode));
            zip_entries(root, &path, out)?;
        } else {
            out.push(ZipEntry::File(name, path, mode, meta.len()));
        }
    }
    Ok(())
}

fn zip_file<W: std::io::Write + std::io::Seek>(
    zip: &mut zip::ZipWriter<W>,
    (name, path, mode, len): (&str, &Path, u32, u64),
    level: Option<i64>,
) -> zip::result::ZipResult<()> {
    let method = if level.is_some() { zip::CompressionMethod::Deflated } else { zip::CompressionMethod::Stored };
    let options = SimpleFileOptions::default()
        .compression_method(method)
        .compression_level(level)
        .unix_permissions(mode)
        .large_file(len >= u32::MAX as u64);
    zip.start_file(name, options)?;
    std::io::copy(&mut File::open(path)?, zip)?;
    Ok(())
}

/// Zips `Payload/` into `out`. Files are deflated on every core, each thread
/// into its own part, and the parts are then merged without recompressing:
/// same size as before, several times faster than one thread. (Storing
/// uncompressed is faster still, but nearly triples the size to keep and to
/// upload, which costs more than it saves.)
fn package_ipa(app_root: &Path, out: &Path) -> Result<(), CoreError> {
    let threads = std::thread::available_parallelism().map(|n| n.get()).unwrap_or(1).min(8);
    package_ipa_with(app_root, out, Some(6), threads)
}

/// `level: None` stores files uncompressed.
pub(crate) fn package_ipa_with(app_root: &Path, out: &Path, level: Option<i64>, threads: usize) -> Result<(), CoreError> {
    let write = || -> zip::result::ZipResult<()> {
        let mut entries = Vec::new();
        zip_entries(app_root, &app_root.join("Payload"), &mut entries)?;
        let mut zip = zip::ZipWriter::new(File::create(out)?);
        zip.add_directory("Payload/", SimpleFileOptions::default())?;
        let mut files = Vec::new();
        for entry in &entries {
            match entry {
                ZipEntry::Dir(name, mode) => {
                    zip.add_directory(name.as_str(), SimpleFileOptions::default().unix_permissions(*mode))?
                }
                ZipEntry::Link(name, target) => zip.add_symlink(name.as_str(), target.as_str(), SimpleFileOptions::default())?,
                ZipEntry::File(name, path, mode, len) => files.push((name.as_str(), path.as_path(), *mode, *len)),
            }
        }
        let total: u64 = files.iter().map(|f| f.3).sum();
        if threads <= 1 || files.len() < 2 || total < 8 * 1024 * 1024 {
            for file in files {
                zip_file(&mut zip, file, level)?;
            }
            zip.finish()?;
            return Ok(());
        }

        // Biggest files first, each to the least-loaded group.
        let mut order: Vec<usize> = (0..files.len()).collect();
        order.sort_by_key(|&i| std::cmp::Reverse(files[i].3));
        let mut groups: Vec<(u64, Vec<usize>)> = vec![(0, Vec::new()); threads];
        for i in order {
            let group = groups.iter_mut().min_by_key(|g| g.0).expect("threads > 1");
            group.0 += files[i].3;
            group.1.push(i);
        }
        let parts: Vec<PathBuf> = (0..threads).map(|n| out.with_extension(format!("part{n}"))).collect();
        let results: Vec<zip::result::ZipResult<()>> = std::thread::scope(|scope| {
            let handles: Vec<_> = groups
                .iter()
                .zip(&parts)
                .map(|((_, indices), part)| {
                    let files = &files;
                    scope.spawn(move || -> zip::result::ZipResult<()> {
                        let mut writer = zip::ZipWriter::new(File::create(part)?);
                        let mut indices = indices.clone();
                        indices.sort_unstable(); // keep the bundle's order within a part
                        for i in indices {
                            zip_file(&mut writer, files[i], level)?;
                        }
                        writer.finish()?;
                        Ok(())
                    })
                })
                .collect();
            handles
                .into_iter()
                .map(|h| h.join().unwrap_or_else(|_| Err(std::io::Error::other("packaging thread panicked").into())))
                .collect()
        });
        let merged = results.into_iter().collect::<zip::result::ZipResult<()>>().and_then(|()| {
            for part in &parts {
                zip.merge_archive(zip::ZipArchive::new(File::open(part)?)?)?;
            }
            zip.finish()?;
            Ok(())
        });
        for part in &parts {
            let _ = fs::remove_file(part);
        }
        merged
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

/// Removes an app's unpacked `Payload/` (most of its disk use) once
/// `signed.ipa` holds the same bundle. Keeps a copy of the profile first.
pub(crate) fn discard_unpacked(app_root: &Path) -> bool {
    let payload = app_root.join("Payload");
    if !payload.is_dir() || !app_root.join("signed.ipa").is_file() {
        return false;
    }
    let profile = app_root.join("embedded.mobileprovision");
    if !profile.is_file() {
        if let Ok(app) = find_app_dir(&payload) {
            let _ = fs::copy(app.join("embedded.mobileprovision"), &profile);
        }
    }
    fs::remove_dir_all(&payload).is_ok()
}

/// The signed bundle to install, unpacking `signed.ipa` again if its
/// `Payload/` was removed to save space.
pub(crate) fn unpacked_app(app_root: &Path, app_dir_name: &str) -> Result<PathBuf, CoreError> {
    let app_dir = app_root.join("Payload").join(app_dir_name);
    if app_dir.is_dir() {
        return Ok(app_dir);
    }
    let signed = app_root.join("signed.ipa");
    if !signed.is_file() {
        return Err(CoreError::internal("The signed app is missing. Sign it again."));
    }
    let _ = fs::remove_dir_all(app_root.join("Payload"));
    extract(&signed, app_root)?;
    if app_dir.is_dir() {
        Ok(app_dir)
    } else {
        Err(CoreError::internal("The signed app is missing. Sign it again."))
    }
}

/// Frees the unpacked copy of a library app (see `discard_unpacked`).
/// False when there was nothing to remove or the core isn't running.
#[uniffi::export]
pub fn discard_unpacked_app(id: String) -> bool {
    core().map(|c| discard_unpacked(&c.storage_dir.join("apps").join(id))).unwrap_or(false)
}

pub(crate) async fn blocking<T: Send + 'static>(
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

/// Re-signs an app Signer signed before, from its kept `original.ipa`, with
/// the same options. Tweaks and the custom icon come from the app's folder
/// (`options.tweak_paths` / `icon_images` are ignored). Signs into a fresh
/// folder and swaps it in only on success, so a failed refresh keeps the app.
#[uniffi::export]
pub async fn refresh_app(
    id: String,
    team_id: String,
    options: SignOptions,
    progress: Arc<dyn SignProgress>,
    cert_handler: Arc<dyn CertificateLimitHandler>,
) -> Result<SignedApp, CoreError> {
    join(spawn(async move {
        let apps = core()?.storage_dir.join("apps");
        let app_root = apps.join(&id);
        let original = app_root.join("original.ipa");
        if !original.is_file() {
            return Err(CoreError::internal("The original IPA for this app is missing. Import it again."));
        }
        let mut options = options;
        options.tweak_paths = kept_tweaks(&app_root);
        options.icon_images = kept_icons(&app_root);

        let staging = apps.join(format!("{id}.refresh"));
        let _ = fs::remove_dir_all(&staging);
        let result = sign_inner(
            &staging,
            &id,
            &original.display().to_string(),
            &team_id,
            &options,
            progress,
            cert_handler,
        )
        .await;
        match result {
            Ok(app) => {
                let old = apps.join(format!("{id}.old"));
                let _ = fs::remove_dir_all(&old);
                fs::rename(&app_root, &old).map_err(CoreError::internal)?;
                if let Err(e) = fs::rename(&staging, &app_root) {
                    let _ = fs::rename(&old, &app_root); // put the previous version back
                    return Err(CoreError::internal(format!("Couldn't replace the old copy: {e}")));
                }
                let _ = fs::remove_dir_all(&old);
                tracing::info!("Refreshed {}", app.name);
                Ok(app)
            }
            Err(e) => {
                let _ = fs::remove_dir_all(&staging);
                Err(e)
            }
        }
    })?)
    .await
}

fn kept_tweaks(app_root: &Path) -> Vec<String> {
    let mut paths: Vec<String> = fs::read_dir(app_root.join("tweaks"))
        .into_iter()
        .flat_map(|d| d.flatten())
        .map(|e| e.path().display().to_string())
        .collect();
    paths.sort();
    paths
}

fn kept_icons(app_root: &Path) -> Vec<IconImage> {
    fs::read_dir(app_root.join("custom-icons"))
        .into_iter()
        .flat_map(|d| d.flatten())
        .filter_map(|e| {
            let name = e.file_name().to_string_lossy().to_string();
            fs::read(e.path()).ok().map(|png| IconImage { file_name: name, png })
        })
        .collect()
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
    let started = std::time::Instant::now();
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
    let unpacked_at = started.elapsed();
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
    let custom_icon = options.icon_images.iter().max_by_key(|i| i.png.len());
    let has_icon = match custom_icon {
        Some(custom) => fs::write(app_root.join("icon.png"), &custom.png).is_ok(),
        None => icon.is_some_and(|p| fs::copy(p, app_root.join("icon.png")).is_ok()),
    };
    if !options.icon_images.is_empty() {
        let dir = app_root.join("custom-icons");
        let _ = fs::create_dir_all(&dir);
        for image in &options.icon_images {
            if let Some(name) = Path::new(&image.file_name).file_name() {
                let _ = fs::write(dir.join(name), &image.png);
            }
        }
    }

    if !options.tweak_paths.is_empty() {
        progress.update(0.01, "Injecting tweaks".into());
        let kept = keep_tweaks(app_root, &options.tweak_paths)?;
        let app_dir = app_dir.clone();
        blocking(move || crate::tweaks::inject(&app_dir, &kept).map(|_| ())).await?;
    }

    let (signed_dir, warnings) = match options.certificate.as_ref() {
        Some(signing) => {
            progress.update(0.3, "Signing with certificate".into());
            let warnings = crate::certsign::sign_with_certificate(&app_dir, signing, options).await?;
            (app_dir.clone(), warnings)
        }
        None => (sign_with_apple_id(&app_dir, team_id, options, progress.clone(), cert_handler).await?, Vec::new()),
    };

    progress.update(0.88, "Packaging".into());
    let signed_at = started.elapsed();
    {
        let app_root = app_root.to_path_buf();
        blocking(move || package_ipa(&app_root, &app_root.join("signed.ipa"))).await?;
    }
    let _ = fs::copy(signed_dir.join("embedded.mobileprovision"), app_root.join("embedded.mobileprovision"));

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
        warnings,
    };
    progress.update(1.0, "Done".into());
    let total = started.elapsed();
    tracing::info!(
        "Signed {} as {} in {:.1}s (unpack {:.1}s, sign {:.1}s, package {:.1}s)",
        app.name,
        app.bundle_id,
        total.as_secs_f64(),
        unpacked_at.as_secs_f64(),
        (signed_at - unpacked_at).as_secs_f64(),
        (total - signed_at).as_secs_f64()
    );
    Ok(app)
}

/// The Apple ID path: App IDs, capabilities and profiles from Apple, signed by
/// isideload. Returns the signed app folder.
async fn sign_with_apple_id(
    app_dir: &Path,
    team_id: &str,
    options: &SignOptions,
    progress: Arc<dyn SignProgress>,
    cert_handler: Arc<dyn CertificateLimitHandler>,
) -> Result<PathBuf, CoreError> {
    let app_dir = app_dir.to_path_buf();
    // Developer session + team from the signed-in account.
    let (dev, team, email) = {
        let guard = SESSION.lock().await;
        let session = guard.as_ref().ok_or(CoreError::NotSignedIn)?;
        (session.dev.clone(), session.team(team_id)?, session.info.email.clone())
    };

    let mut dev = dev;
    if options.extended_virtual_addressing {
        progress.update(0.01, "Enabling extended virtual addressing".into());
        let info = read_plist(&app_dir.join("Info.plist"))?;
        let bundle_id = string(&info, "CFBundleIdentifier").unwrap_or_default();
        let name = display_name(&info).unwrap_or_else(|| bundle_id.clone());
        let app_id = if options.exact_bundle_id {
            bundle_id.clone()
        } else {
            format!("{bundle_id}.{}", team.team_id)
        };
        enable_extended_va(&mut dev, &team, &app_id, &name).await?;
    }
    if let Some(udid) = options.device_udid.as_deref().filter(|u| !u.is_empty()) {
        progress.update(0.01, "Registering this device".into());
        use isideload::dev::developer_session::DevicesApi;
        let name = options.device_name.clone().unwrap_or_else(|| "iPhone".into());
        dev.ensure_device_registered(&team, &name, udid, None).await.map_err(CoreError::auth)?;
    } else {
        tracing::warn!("Device UDID unknown; signing without registering it (import a pairing file first)");
    }

    if options.share_main_app_id && !options.remove_extensions {
        tracing::info!("Extensions kept, sharing the main app's App ID and profile");
    }

    let mut sideloader = Sideloader::<_, ExtensionsBehaviorCallbackBox>::new(
        dev,
        email,
        TeamSelection::First,
        MaxCertsBehavior::Prompt(cert_prompt(cert_handler)),
        MACHINE_NAME.to_string(),
        Box::new(ForeignStorage(core()?.secure_store.clone())),
        ExtensionsBehaviorSelection::Fixed(if options.share_main_app_id {
            ExtensionsBehavior::ReuseMain
        } else {
            ExtensionsBehavior::RegisterAll
        }),
        false,
    );
    sideloader.set_exact_bundle_id(options.exact_bundle_id);
    sideloader.set_strip_groups_icloud(options.strip_groups_icloud);
    sideloader.set_keep_info_bundle_id(options.keep_info_bundle_id && !options.exact_bundle_id);
    if options.exact_bundle_id {
        tracing::info!("Keeping the exact bundle ID (no team ID suffix)");
    }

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
        .map_err(|e| {
            let error = CoreError::auth(e);
            match error {
                CoreError::Auth { message } if options.exact_bundle_id => CoreError::Auth {
                    message: format!(
                        "{message}\n\nThe exact bundle ID may belong to another developer team. Turn off \"Keep exact bundle ID\" to sign with your team ID added."
                    ),
                },
                other => other,
            }
        })?;
    if let Some(special) = special {
        tracing::warn!("{special:?} detected: it may need a pairing file injected, which isn't supported yet");
    }

    Ok(signed_dir)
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

    #[test]
    fn kept_files_are_found() {
        let root = std::env::temp_dir().join("signer-kept-test");
        let _ = fs::remove_dir_all(&root);
        fs::create_dir_all(root.join("tweaks/Thing.framework")).unwrap();
        fs::write(root.join("tweaks/a.deb"), b"x").unwrap();
        fs::create_dir_all(root.join("custom-icons")).unwrap();
        fs::write(root.join("custom-icons/SignerIcon60x60@3x.png"), b"png").unwrap();
        let tweaks = kept_tweaks(&root);
        assert_eq!(tweaks.len(), 2);
        assert!(tweaks[0].ends_with("Thing.framework") && tweaks[1].ends_with("a.deb"));
        let icons = kept_icons(&root);
        assert_eq!(icons.len(), 1);
        assert_eq!(icons[0].file_name, "SignerIcon60x60@3x.png");
        assert!(kept_tweaks(&root.join("missing")).is_empty());
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn versions_compare() {
        assert!(version_less("15.0", "16"));
        assert!(version_less("16", "16.1"));
        assert!(!version_less("17.0", "16.4"));
        assert!(!version_less("16.0", "16"));
    }

    #[test]
    fn icon_bases() {
        assert_eq!(icon_base("SignerIcon60x60@3x.png"), "SignerIcon60x60");
        assert_eq!(icon_base("SignerIcon83.5x83.5@2x~ipad.png"), "SignerIcon83.5x83.5");
    }

    #[test]
    fn info_changes() {
        let dir = std::env::temp_dir().join("signer-info-test");
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        let mut info = Dictionary::new();
        info.insert("CFBundleIconName".into(), Value::String("AppIcon".into()));
        info.insert("UISupportedDevices".into(), Value::Array(vec![]));
        info.insert("Junk".into(), Value::Boolean(true));
        let options = SignOptions {
            custom_version: Some("9.9".into()),
            custom_build: Some("42".into()),
            file_sharing: true,
            allow_all_devices: true,
            promotion: true,
            game_mode: true,
            minimum_os: Some("15.0".into()),
            icon_images: vec![
                IconImage { file_name: "SignerIcon60x60@3x.png".into(), png: vec![1] },
                IconImage { file_name: "SignerIcon76x76@2x~ipad.png".into(), png: vec![2] },
            ],
            plist_edits: vec![
                PlistEdit { key: "Junk".into(), value: PlistValue::Remove },
                PlistEdit { key: "Custom".into(), value: PlistValue::Integer { value: 7 } },
            ],
            ..SignOptions::plain()
        };
        apply_info_changes(&dir, &mut info, &options).unwrap();
        assert_eq!(string(&info, "CFBundleShortVersionString").as_deref(), Some("9.9"));
        assert_eq!(string(&info, "CFBundleVersion").as_deref(), Some("42"));
        assert_eq!(info.get("UIFileSharingEnabled"), Some(&Value::Boolean(true)));
        assert!(!info.contains_key("UISupportedDevices"));
        assert!(!info.contains_key("CFBundleIconName"));
        assert!(!info.contains_key("Junk"));
        assert_eq!(info.get("Custom"), Some(&Value::Integer(7.into())));
        assert_eq!(info.get("CADisableMinimumFrameDurationOnPhone"), Some(&Value::Boolean(true)));
        let ipad = info["CFBundleIcons~ipad"].as_dictionary().unwrap()["CFBundlePrimaryIcon"]
            .as_dictionary().unwrap()["CFBundleIconFiles"].as_array().unwrap().len();
        assert_eq!(ipad, 2);
        assert!(dir.join("SignerIcon60x60@3x.png").exists());
        let _ = fs::remove_dir_all(&dir);
    }

    /// Real-IPA tweak injection, left on disk for otool:
    /// SIGNER_TEST_IPA=a.ipa SIGNER_TEST_TWEAKS=x.deb,y.dylib SIGNER_TEST_OUT=/tmp/out \
    ///   cargo test -p signer-core --lib inject_real_ipa -- --ignored
    #[test]
    #[ignore]
    fn inject_real_ipa() {
        let ipa = std::env::var("SIGNER_TEST_IPA").expect("set SIGNER_TEST_IPA");
        let tweaks: Vec<PathBuf> = std::env::var("SIGNER_TEST_TWEAKS")
            .expect("set SIGNER_TEST_TWEAKS")
            .split(',')
            .map(PathBuf::from)
            .collect();
        let out = PathBuf::from(std::env::var("SIGNER_TEST_OUT").expect("set SIGNER_TEST_OUT"));
        let _ = fs::remove_dir_all(&out);
        fs::create_dir_all(&out).unwrap();
        extract(Path::new(&ipa), &out).unwrap();
        let app = find_app_dir(&out.join("Payload")).unwrap();
        let options = SignOptions {
            file_sharing: true,
            promotion: true,
            minimum_os: Some("15.0".into()),
            icon_images: vec![IconImage { file_name: "SignerIcon60x60@3x.png".into(), png: vec![0x89, b'P', b'N', b'G'] }],
            ..SignOptions::plain()
        };
        apply_options(&app, &options).unwrap();
        let loaded = crate::tweaks::inject(&app, &tweaks).unwrap();
        println!("app: {}", app.display());
        println!("injected: {loaded:?}");
        assert!(!loaded.is_empty());
    }

    /// Removing the unpacked copy keeps the profile, and installing unpacks
    /// signed.ipa again with the same files, permissions and symlinks.
    #[test]
    fn discard_and_unpack_again() {
        let root = std::env::temp_dir().join(format!("signer-unpack-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        let app = root.join("Payload/Demo.app");
        fs::create_dir_all(app.join("Frameworks/A.framework/Versions/A")).unwrap();
        fs::write(app.join("Demo"), b"binary").unwrap();
        fs::set_permissions(app.join("Demo"), fs::Permissions::from_mode(0o755)).unwrap();
        fs::write(app.join("embedded.mobileprovision"), b"profile").unwrap();
        fs::write(app.join("Frameworks/A.framework/Versions/A/A"), b"lib").unwrap();
        std::os::unix::fs::symlink("Versions/A/A", app.join("Frameworks/A.framework/A")).unwrap();

        fs::write(app.join("big.bin"), vec![7u8; 9 * 1024 * 1024]).unwrap(); // over the threaded-packaging floor
        assert!(!discard_unpacked(&root), "no signed.ipa yet: must keep Payload");
        package_ipa_with(&root, &root.join("signed.ipa"), Some(6), 4).unwrap();
        assert!(discard_unpacked(&root));
        assert!(!root.join("Payload").exists());
        assert_eq!(fs::read(root.join("embedded.mobileprovision")).unwrap(), b"profile");

        let again = unpacked_app(&root, "Demo.app").unwrap();
        assert_eq!(fs::read(again.join("Demo")).unwrap(), b"binary");
        assert_eq!(fs::metadata(again.join("Demo")).unwrap().permissions().mode() & 0o777, 0o755);
        let link = again.join("Frameworks/A.framework/A");
        assert!(fs::symlink_metadata(&link).unwrap().file_type().is_symlink());
        assert_eq!(fs::read(&link).unwrap(), b"lib");
        assert_eq!(fs::read(again.join("big.bin")).unwrap().len(), 9 * 1024 * 1024);
        assert!(unpacked_app(&root, "Other.app").is_err());
        let _ = fs::remove_dir_all(&root);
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
            ..SignOptions::plain()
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

        apply_options(&app, &SignOptions { remove_extensions: true, ..SignOptions::plain() }).unwrap();
        let mut left = Vec::new();
        nested_bundles(&app, &mut left);
        assert!(left.is_empty(), "extensions left: {left:?}");
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn customize_options_edit_bundle() {
        let root = std::env::temp_dir().join(format!("signer-custom-{}", std::process::id()));
        let app = root.join("Payload/Demo.app");
        let _ = fs::remove_dir_all(&root);
        for dir in ["PlugIns/Share.appex", "PlugIns/Widget.appex", "Watch/DemoWatch.app"] {
            fs::create_dir_all(app.join(dir)).unwrap();
            let mut d = Dictionary::new();
            d.insert("CFBundleIdentifier".into(), Value::String(format!("com.example.demo.{}", dir.len())));
            write_plist(&app.join(dir).join("Info.plist"), &d).unwrap();
        }
        let mut info = Dictionary::new();
        info.insert("CFBundleIdentifier".into(), Value::String("com.example.demo".into()));
        info.insert("CFBundleDisplayName".into(), Value::String("Demo".into()));
        info.insert("UIRequiresFullScreen".into(), Value::Boolean(true));
        write_plist(&app.join("Info.plist"), &info).unwrap();

        let options = SignOptions {
            remove_watch_app: true,
            removed_extensions: vec!["PlugIns/Widget.appex".into(), "../escape".into()],
            unlock_orientations: true,
            appearance: Some("Dark".into()),
            disable_liquid_glass: true,
            name_prefix: Some("✦ ".into()),
            name_suffix: Some("+".into()),
            ..SignOptions::plain()
        };
        apply_options(&app, &options).unwrap();
        assert!(!app.join("Watch").exists());
        assert!(!app.join("PlugIns/Widget.appex").exists());
        assert!(app.join("PlugIns/Share.appex").exists());
        let info = read_plist(&app.join("Info.plist")).unwrap();
        assert_eq!(string(&info, "CFBundleDisplayName").as_deref(), Some("✦ Demo+"));
        assert_eq!(string(&info, "UIUserInterfaceStyle").as_deref(), Some("Dark"));
        assert_eq!(info.get("UIDesignRequiresCompatibility").and_then(Value::as_boolean), Some(true));
        assert!(info.get("UIRequiresFullScreen").is_none());
        assert_eq!(info.get("UISupportedInterfaceOrientations").and_then(Value::as_array).map(Vec::len), Some(4));
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn strips_group_and_icloud_entitlements() {
        let mut d = Dictionary::new();
        for key in ["com.apple.security.application-groups", "com.apple.developer.icloud-container-identifiers",
                    "com.apple.developer.ubiquity-kvstore-identifier", "get-task-allow"] {
            d.insert(key.into(), Value::Boolean(true));
        }
        isideload::sideload::sign::strip_groups_and_icloud(&mut d);
        assert_eq!(d.keys().collect::<Vec<_>>(), vec!["get-task-allow"]);
    }
}
