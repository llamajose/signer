//! Tweak injection: .dylib / .framework / .zip / .deb in, patched app bundle out.
//!
//! Injected code goes into `<App>.app/Frameworks/`, the main executable gets a
//! LC_LOAD_DYLIB for each tweak, and references to CydiaSubstrate (or
//! libsubstrate / libsubstitute) are rewritten to the bundled ElleKit.
//! Objective-C hooks (MSHookMessageEx) work without a jailbreak; inline C
//! function hooks (MSHookFunction) generally need JIT.

use std::collections::BTreeMap;
use std::fs;
use std::io::{Cursor, Read};
use std::path::{Path, PathBuf};

use crate::CoreError;
use crate::macho;

const ELLEKIT: &[u8] = include_bytes!("../assets/libellekit.dylib");
const ELLEKIT_NAME: &str = "libellekit.dylib";
const SUBSTRATE_NAMES: [&str; 5] =
    ["CydiaSubstrate", "libsubstrate.dylib", "libsubstitute.dylib", "libellekit.dylib", "libhooker.dylib"];

fn err(msg: impl Into<String>) -> CoreError {
    CoreError::Internal { message: msg.into() }
}

/// Something to put in the app's Frameworks folder.
#[derive(Debug)]
enum Item {
    Dylib { name: String, data: Vec<u8>, inject: bool },
    /// files: path inside the .framework → bytes
    Framework { name: String, files: BTreeMap<String, Vec<u8>>, inject: bool },
}

impl Item {
    fn name(&self) -> &str {
        match self {
            Item::Dylib { name, .. } | Item::Framework { name, .. } => name,
        }
    }
}

// ---------- reading inputs ----------

fn read_dir_files(root: &Path, dir: &Path, out: &mut BTreeMap<String, Vec<u8>>) -> Result<(), CoreError> {
    for entry in fs::read_dir(dir).map_err(CoreError::internal)?.flatten() {
        let path = entry.path();
        let meta = fs::symlink_metadata(&path).map_err(CoreError::internal)?;
        if meta.file_type().is_symlink() {
            continue;
        } else if meta.is_dir() {
            read_dir_files(root, &path, out)?;
        } else {
            let rel = path.strip_prefix(root).unwrap_or(&path).to_string_lossy().to_string();
            out.insert(rel, fs::read(&path).map_err(CoreError::internal)?);
        }
    }
    Ok(())
}

/// Strip "./" and rootless "var/jb/" prefixes from a package path.
fn normalize(path: &str) -> String {
    let p = path.trim_start_matches("./").trim_start_matches('/');
    p.strip_prefix("var/jb/").unwrap_or(p).to_string()
}

/// Sorts package files into dylibs to inject, support libraries and frameworks.
fn items_from_files(files: Vec<(String, Vec<u8>)>, source: &str) -> Vec<Item> {
    let mut items = Vec::new();
    let mut frameworks: BTreeMap<String, BTreeMap<String, Vec<u8>>> = BTreeMap::new();
    for (raw, data) in files {
        let path = normalize(&raw);
        let parts: Vec<&str> = path.split('/').collect();
        let file = *parts.last().unwrap_or(&"");

        // Frameworks anywhere: .../X.framework/...
        if let Some(i) = parts.iter().position(|p| p.ends_with(".framework")) {
            let rel = parts[i + 1..].join("/");
            if !rel.is_empty() {
                frameworks.entry(parts[i].to_string()).or_default().insert(rel, data);
            }
            continue;
        }
        if !file.ends_with(".dylib") || !macho::is_macho(&data) {
            continue;
        }
        if SUBSTRATE_NAMES.contains(&file) {
            continue; // ElleKit replaces these
        }
        let dir = parts[..parts.len().saturating_sub(1)].join("/");
        let inject = matches!(
            dir.as_str(),
            "Library/MobileSubstrate/DynamicLibraries" | "usr/lib/TweakInject" | "Library/TweakInject" | ""
        );
        items.push(Item::Dylib { name: file.to_string(), data, inject });
    }
    for (name, files) in frameworks {
        if name == "CydiaSubstrate.framework" {
            continue;
        }
        // A framework from a package is a dependency unless it's all there is.
        items.push(Item::Framework { name, files, inject: false });
    }
    if items.iter().all(|i| matches!(i, Item::Framework { .. })) {
        for item in items.iter_mut() {
            if let Item::Framework { inject, .. } = item {
                *inject = true;
            }
        }
    }
    if items.is_empty() {
        tracing::warn!("{source}: no dylibs or frameworks found");
    }
    items
}

pub(crate) fn decompress(name: &str, data: &[u8]) -> Result<Vec<u8>, CoreError> {
    let mut out = Vec::new();
    if name.ends_with(".gz") {
        flate2::read::GzDecoder::new(data).read_to_end(&mut out).map_err(CoreError::internal)?;
    } else if name.ends_with(".xz") {
        lzma_rs::xz_decompress(&mut Cursor::new(data), &mut out).map_err(|e| err(format!("xz: {e:?}")))?;
    } else if name.ends_with(".lzma") {
        lzma_rs::lzma_decompress(&mut Cursor::new(data), &mut out).map_err(|e| err(format!("lzma: {e:?}")))?;
    } else if name.ends_with(".zst") {
        ruzstd::decoding::StreamingDecoder::new(Cursor::new(data))
            .map_err(|e| err(format!("zstd: {e}")))?
            .read_to_end(&mut out)
            .map_err(CoreError::internal)?;
    } else if name.ends_with(".tar") {
        out = data.to_vec();
    } else {
        return Err(err(format!("Unsupported .deb compression: {name}")));
    }
    Ok(out)
}

/// Reads data.tar.* out of a .deb (an `ar` archive).
pub(crate) fn deb_files(bytes: &[u8]) -> Result<Vec<(String, Vec<u8>)>, CoreError> {
    if !bytes.starts_with(b"!<arch>\n") {
        return Err(err("That .deb isn't a valid Debian package."));
    }
    let mut at = 8;
    while at + 60 <= bytes.len() {
        let header = &bytes[at..at + 60];
        let name = String::from_utf8_lossy(&header[..16]).trim().trim_end_matches('/').to_string();
        let size: usize = String::from_utf8_lossy(&header[48..58])
            .trim()
            .parse()
            .map_err(|_| err("Corrupt .deb (bad member size)"))?;
        let start = at + 60;
        let end = start + size;
        if end > bytes.len() {
            return Err(err("Corrupt .deb (member runs past the end)"));
        }
        if name.starts_with("data.tar") {
            let tar_bytes = decompress(&name, &bytes[start..end])?;
            let mut archive = tar::Archive::new(Cursor::new(tar_bytes));
            let mut files = Vec::new();
            for entry in archive.entries().map_err(CoreError::internal)? {
                let mut entry = entry.map_err(CoreError::internal)?;
                if !entry.header().entry_type().is_file() {
                    continue;
                }
                let path = entry.path().map_err(CoreError::internal)?.to_string_lossy().to_string();
                let mut data = Vec::new();
                entry.read_to_end(&mut data).map_err(CoreError::internal)?;
                files.push((path, data));
            }
            return Ok(files);
        }
        at = end + (size % 2);
    }
    Err(err("That .deb has no data archive."))
}

fn zip_files(path: &Path) -> Result<Vec<(String, Vec<u8>)>, CoreError> {
    let file = fs::File::open(path).map_err(CoreError::internal)?;
    let mut zip = zip::ZipArchive::new(file).map_err(|_| err("That .zip can't be opened."))?;
    let mut files = Vec::new();
    for i in 0..zip.len() {
        let mut entry = zip.by_index(i).map_err(CoreError::internal)?;
        if entry.is_dir() || entry.name().starts_with("__MACOSX") || entry.is_symlink() {
            continue;
        }
        let name = entry.name().to_string();
        let mut data = Vec::new();
        entry.read_to_end(&mut data).map_err(CoreError::internal)?;
        files.push((name, data));
    }
    Ok(files)
}

fn read_input(path: &Path) -> Result<Vec<Item>, CoreError> {
    let name = path.file_name().map(|n| n.to_string_lossy().to_string()).unwrap_or_default();
    let lower = name.to_lowercase();
    if path.is_dir() && lower.ends_with(".framework") {
        let mut files = BTreeMap::new();
        read_dir_files(path, path, &mut files)?;
        return Ok(vec![Item::Framework { name, files, inject: true }]);
    }
    let bytes = fs::read(path).map_err(|e| err(format!("Can't read {name}: {e}")))?;
    if lower.ends_with(".deb") {
        Ok(items_from_files(deb_files(&bytes)?, &name))
    } else if lower.ends_with(".zip") {
        Ok(items_from_files(zip_files(path)?, &name))
    } else if macho::is_macho(&bytes) {
        Ok(vec![Item::Dylib { name, data: bytes, inject: true }])
    } else {
        Err(err(format!("{name} isn't a .dylib, .framework, .zip or .deb")))
    }
}

// ---------- injection ----------

fn framework_binary_name(name: &str, files: &BTreeMap<String, Vec<u8>>) -> String {
    files
        .get("Info.plist")
        .and_then(|b| plist::Value::from_reader(Cursor::new(b)).ok())
        .and_then(|v| v.into_dictionary())
        .and_then(|d| d.get("CFBundleExecutable").and_then(|v| v.as_string()).map(str::to_string))
        .unwrap_or_else(|| name.trim_end_matches(".framework").to_string())
}

/// Where a reference to a bundled library should point instead.
fn redirect(path: &str, bundled: &BTreeMap<String, String>) -> Option<String> {
    let file = path.rsplit('/').next().unwrap_or(path);
    if SUBSTRATE_NAMES.contains(&file) {
        return Some(format!("@rpath/{ELLEKIT_NAME}"));
    }
    if path.starts_with("@") && !path.starts_with("@rpath/") {
        return None; // @executable_path / @loader_path: leave alone
    }
    // "/Library/Frameworks/X.framework/X", "/usr/lib/libX.dylib", rootless variants…
    if let Some(i) = path.find(".framework/") {
        let start = path[..i].rfind('/').map(|s| s + 1).unwrap_or(0);
        let fw = &path[start..i + ".framework".len()];
        return bundled.get(fw).cloned();
    }
    bundled.get(file).cloned()
}

fn uses_substrate(bytes: &[u8]) -> bool {
    macho::inspect(bytes, |s| s.dylib_paths())
        .map(|slices| {
            slices.iter().flatten().any(|p| SUBSTRATE_NAMES.contains(&p.rsplit('/').next().unwrap_or(p)))
        })
        .unwrap_or(false)
}

/// Injects tweaks into the app at `app_dir`. Returns the load paths added to
/// the main executable.
pub(crate) fn inject(app_dir: &Path, inputs: &[PathBuf]) -> Result<Vec<String>, CoreError> {
    if inputs.is_empty() {
        return Ok(Vec::new());
    }
    let info = plist::Value::from_file(app_dir.join("Info.plist"))
        .ok()
        .and_then(|v| v.into_dictionary())
        .ok_or_else(|| err("Can't read the app's Info.plist"))?;
    let exe_name = info
        .get("CFBundleExecutable")
        .and_then(|v| v.as_string())
        .ok_or_else(|| err("The app has no CFBundleExecutable"))?;
    let exe_path = app_dir.join(exe_name);
    let mut exe = fs::read(&exe_path).map_err(CoreError::internal)?;
    if macho::inspect(&exe, |s| s.is_encrypted())?.into_iter().any(|e| e) {
        return Err(err(
            "This app is still encrypted (straight from the App Store), so tweaks can't be injected. Use a decrypted IPA.",
        ));
    }

    let mut items = Vec::new();
    for input in inputs {
        let found = read_input(input)?;
        if found.is_empty() {
            return Err(err(format!(
                "{} has no dylib or framework to inject.",
                input.file_name().map(|n| n.to_string_lossy()).unwrap_or_default()
            )));
        }
        items.extend(found);
    }

    // Name → @rpath load path for everything we're bundling.
    let mut bundled = BTreeMap::new();
    for item in &items {
        let load = match item {
            Item::Dylib { name, .. } => format!("@rpath/{name}"),
            Item::Framework { name, files, .. } => format!("@rpath/{name}/{}", framework_binary_name(name, files)),
        };
        bundled.insert(item.name().to_string(), load);
    }

    let frameworks = app_dir.join("Frameworks");
    fs::create_dir_all(&frameworks).map_err(CoreError::internal)?;
    let mut needs_ellekit = false;
    let mut to_load = Vec::new();

    for item in items {
        match item {
            Item::Dylib { name, mut data, inject } => {
                needs_ellekit |= uses_substrate(&data);
                let own = bundled[&name].clone();
                macho::edit(&mut data, |s| {
                    s.set_id(&own);
                    s.rewrite_paths(|p| redirect(p, &bundled));
                    Ok(())
                })
                .map_err(|e| err(format!("{name}: {e}")))?;
                fs::write(frameworks.join(&name), &data).map_err(CoreError::internal)?;
                if inject {
                    to_load.push(own);
                }
                tracing::info!("Added {name}{}", if inject { " (injected)" } else { "" });
            }
            Item::Framework { name, mut files, inject } => {
                let binary = framework_binary_name(&name, &files);
                let own = bundled[&name].clone();
                if let Some(data) = files.get_mut(&binary) {
                    needs_ellekit |= uses_substrate(data);
                    macho::edit(data, |s| {
                        s.set_id(&own);
                        s.rewrite_paths(|p| redirect(p, &bundled));
                        Ok(())
                    })
                    .map_err(|e| err(format!("{name}: {e}")))?;
                }
                let dir = frameworks.join(&name);
                let _ = fs::remove_dir_all(&dir);
                for (rel, data) in &files {
                    let path = dir.join(rel);
                    if let Some(parent) = path.parent() {
                        fs::create_dir_all(parent).map_err(CoreError::internal)?;
                    }
                    fs::write(&path, data).map_err(CoreError::internal)?;
                }
                if inject {
                    to_load.push(own);
                }
                tracing::info!("Added {name}{}", if inject { " (injected)" } else { "" });
            }
        }
    }

    if needs_ellekit {
        fs::write(frameworks.join(ELLEKIT_NAME), ELLEKIT).map_err(CoreError::internal)?;
        tracing::info!("Added ElleKit (CydiaSubstrate replacement)");
    }

    macho::edit(&mut exe, |s| {
        s.add_rpath("@executable_path/Frameworks");
        for path in &to_load {
            s.add_dylib(path);
        }
        Ok(())
    })?;
    // Keep the executable bit.
    let perms = fs::metadata(&exe_path).map_err(CoreError::internal)?.permissions();
    fs::write(&exe_path, &exe).map_err(CoreError::internal)?;
    fs::set_permissions(&exe_path, perms).map_err(CoreError::internal)?;
    tracing::info!("Injected {} item(s) into {exe_name}", to_load.len());
    Ok(to_load)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn normalizes_rootless_paths() {
        assert_eq!(normalize("./var/jb/Library/MobileSubstrate/DynamicLibraries/A.dylib"),
                   "Library/MobileSubstrate/DynamicLibraries/A.dylib");
        assert_eq!(normalize("/usr/lib/libX.dylib"), "usr/lib/libX.dylib");
    }

    #[test]
    fn redirects_references() {
        let mut bundled = BTreeMap::new();
        bundled.insert("libcolorpicker.dylib".to_string(), "@rpath/libcolorpicker.dylib".to_string());
        bundled.insert("Alderis.framework".to_string(), "@rpath/Alderis.framework/Alderis".to_string());
        assert_eq!(redirect("/Library/Frameworks/CydiaSubstrate.framework/CydiaSubstrate", &bundled).unwrap(),
                   "@rpath/libellekit.dylib");
        assert_eq!(redirect("/var/jb/usr/lib/libsubstrate.dylib", &bundled).unwrap(), "@rpath/libellekit.dylib");
        assert_eq!(redirect("/var/jb/usr/lib/libcolorpicker.dylib", &bundled).unwrap(), "@rpath/libcolorpicker.dylib");
        assert_eq!(redirect("/var/jb/Library/Frameworks/Alderis.framework/Alderis", &bundled).unwrap(),
                   "@rpath/Alderis.framework/Alderis");
        assert_eq!(redirect("/usr/lib/libSystem.B.dylib", &bundled), None);
        assert_eq!(redirect("@executable_path/Frameworks/X.dylib", &bundled), None);
    }

    #[test]
    fn ellekit_is_bundled() {
        assert!(macho::is_macho(ELLEKIT));
        let ids = macho::inspect(ELLEKIT, |s| {
            s.commands.iter().find(|c| c.cmd == macho::LC_ID_DYLIB).and_then(|c| c.path())
        })
        .unwrap();
        assert_eq!(ids[0].as_deref(), Some("@rpath/libellekit.dylib"));
    }

    #[test]
    fn rejects_non_deb() {
        assert!(deb_files(b"not a deb").is_err());
    }
}
