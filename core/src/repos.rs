//! Cydia/Sileo repositories: package lists, downloads, and which apps a
//! tweak targets.

use std::collections::BTreeMap;
use std::io::Read;
use std::path::PathBuf;
use std::time::Duration;

use crate::portal::{join, spawn};
use crate::CoreError;

#[derive(Debug, Clone, uniffi::Record)]
pub struct RepoPackage {
    pub id: String,
    pub name: String,
    pub version: String,
    pub section: Option<String>,
    pub description: Option<String>,
    pub author: Option<String>,
    /// Dependency groups; each group lists alternatives (package IDs, no versions).
    pub depends: Vec<Vec<String>>,
    pub filename: String,
    pub size: Option<u64>,
    pub icon_url: Option<String>,
    pub depiction_url: Option<String>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct RepoIndex {
    pub url: String,
    pub name: Option<String>,
    /// Free rootless (iphoneos-arm64) packages only, newest version of each.
    pub packages: Vec<RepoPackage>,
    /// How many packages were left out (rootful or paid).
    pub skipped: u32,
}

const USER_AGENT: &str = "Sileo/2.5.1 CoreFoundation/1971 Darwin/23.0.0";

fn client() -> Result<reqwest::Client, CoreError> {
    use reqwest::header::{HeaderMap, HeaderValue};
    let mut headers = HeaderMap::new();
    // Some repos only answer package managers.
    headers.insert("X-Machine", HeaderValue::from_static("iPhone17,2"));
    headers.insert("X-Firmware", HeaderValue::from_static("18.0"));
    headers.insert("X-Unique-ID", HeaderValue::from_static("0123456789abcdef0123456789abcdef01234567"));
    reqwest::Client::builder()
        .user_agent(USER_AGENT)
        .default_headers(headers)
        .timeout(Duration::from_secs(60))
        .build()
        .map_err(|e| CoreError::internal(format!("network setup failed: {e}")))
}

fn base(url: &str) -> String {
    let mut url = url.trim().to_string();
    if !url.contains("://") {
        url = format!("https://{url}");
    }
    url.trim_end_matches('/').to_string()
}

fn decompress(name: &str, data: &[u8]) -> Result<Vec<u8>, CoreError> {
    if name.ends_with(".bz2") {
        let mut out = Vec::new();
        bzip2_rs::DecoderReader::new(data).read_to_end(&mut out).map_err(CoreError::internal)?;
        Ok(out)
    } else if name.ends_with("Packages") {
        Ok(data.to_vec())
    } else {
        crate::tweaks::decompress(name, data)
    }
}

/// Downloads and parses a repo's package list.
#[uniffi::export]
pub async fn fetch_repo(url: String) -> Result<RepoIndex, CoreError> {
    join(spawn(fetch(url))?).await
}

async fn fetch(url: String) -> Result<RepoIndex, CoreError> {
    {
        let base = base(&url);
        let client = client()?;
        let mut packages_text = None;
        let mut tried = Vec::new();
        'layouts: for dir in [base.clone(), format!("{base}/dists/stable/main/binary-iphoneos-arm64")] {
            for file in ["Packages.zst", "Packages.xz", "Packages.bz2", "Packages.gz", "Packages"] {
                let target = format!("{dir}/{file}");
                let Ok(response) = client.get(&target).send().await else { continue };
                if !response.status().is_success() {
                    tried.push(format!("{file}: {}", response.status().as_u16()));
                    continue;
                }
                let Ok(bytes) = response.bytes().await else { continue };
                // Some servers answer 200 with an HTML page for missing files.
                if bytes.starts_with(b"<") {
                    continue;
                }
                if let Ok(data) = decompress(file, &bytes) {
                    packages_text = Some(String::from_utf8_lossy(&data).into_owned());
                    break 'layouts;
                }
            }
        }
        let text = packages_text.ok_or_else(|| {
            CoreError::internal(format!(
                "That isn't a Cydia/Sileo repo, or it refused Signer ({}).",
                if tried.is_empty() { "no answer".to_string() } else { tried.join(", ") }
            ))
        })?;

        let name = match client.get(format!("{base}/Release")).send().await {
            Ok(r) if r.status().is_success() => r.text().await.ok().and_then(|t| {
                let fields = fields(&t);
                fields.get("Label").or_else(|| fields.get("Origin")).cloned()
            }),
            _ => None,
        };

        let (packages, skipped) = parse_packages(&text);
        tracing::info!("Repo {base}: {} packages ({} skipped)", packages.len(), skipped);
        Ok(RepoIndex { url: base, name, packages, skipped })
    }
}

fn fields(stanza: &str) -> BTreeMap<String, String> {
    let mut map = BTreeMap::new();
    let mut last: Option<String> = None;
    for line in stanza.lines() {
        if line.starts_with(' ') || line.starts_with('\t') {
            if let Some(key) = &last {
                if let Some(value) = map.get_mut(key) {
                    let value: &mut String = value;
                    value.push('\n');
                    value.push_str(line.trim());
                }
            }
        } else if let Some((key, value)) = line.split_once(':') {
            let key = key.trim().to_string();
            map.insert(key.clone(), value.trim().to_string());
            last = Some(key);
        }
    }
    map
}

fn parse_depends(value: &str) -> Vec<Vec<String>> {
    value
        .split(',')
        .map(|group| {
            group
                .split('|')
                .map(|alt| alt.split('(').next().unwrap_or("").split(':').next().unwrap_or("").trim().to_string())
                .filter(|alt| !alt.is_empty())
                .collect::<Vec<_>>()
        })
        .filter(|g| !g.is_empty())
        .collect()
}

/// Compares Debian-style versions well enough for picking the newest.
fn version_cmp(a: &str, b: &str) -> std::cmp::Ordering {
    let parts = |s: &str| -> Vec<(u64, String)> {
        s.split(|c: char| !c.is_ascii_alphanumeric())
            .map(|p| {
                let digits: String = p.chars().take_while(char::is_ascii_digit).collect();
                (digits.parse().unwrap_or(0), p[digits.len()..].to_string())
            })
            .collect()
    };
    parts(a).cmp(&parts(b))
}

fn parse_packages(text: &str) -> (Vec<RepoPackage>, u32) {
    let mut newest: BTreeMap<String, RepoPackage> = BTreeMap::new();
    let mut skipped = 0u32;
    for stanza in text.split("\n\n").filter(|s| !s.trim().is_empty()) {
        let f = fields(stanza);
        let (Some(id), Some(version), Some(filename)) = (f.get("Package"), f.get("Version"), f.get("Filename")) else {
            continue;
        };
        let rootless = f.get("Architecture").is_some_and(|a| a == "iphoneos-arm64");
        let paid = f.get("Tag").is_some_and(|t| t.contains("cydia::commercial"));
        if !rootless || paid {
            skipped += 1;
            continue;
        }
        let package = RepoPackage {
            id: id.clone(),
            name: f.get("Name").cloned().unwrap_or_else(|| id.clone()),
            version: version.clone(),
            section: f.get("Section").cloned(),
            description: f.get("Description").map(|d| d.lines().next().unwrap_or("").to_string()),
            author: f.get("Author").or_else(|| f.get("Maintainer")).map(|a| a.split('<').next().unwrap_or(a).trim().to_string()),
            depends: f.get("Depends").or_else(|| f.get("Pre-Depends")).map(|d| parse_depends(d)).unwrap_or_default(),
            filename: filename.clone(),
            size: f.get("Size").and_then(|s| s.parse().ok()),
            icon_url: f.get("Icon").filter(|i| i.starts_with("http")).cloned(),
            depiction_url: f.get("Depiction").filter(|d| d.starts_with("http")).cloned(),
        };
        match newest.get(id) {
            Some(existing) if version_cmp(&existing.version, version).is_ge() => {}
            _ => {
                newest.insert(id.clone(), package);
            }
        }
    }
    let mut packages: Vec<RepoPackage> = newest.into_values().collect();
    packages.sort_by(|a, b| a.name.to_lowercase().cmp(&b.name.to_lowercase()));
    (packages, skipped)
}

/// Downloads a package's .deb into `dest_dir`; returns its path.
#[uniffi::export]
pub async fn download_repo_package(repo_url: String, filename: String, dest_dir: String) -> Result<String, CoreError> {
    join(spawn(download(repo_url, filename, dest_dir))?).await
}

async fn download(repo_url: String, filename: String, dest_dir: String) -> Result<String, CoreError> {
    {
        let url = if filename.starts_with("http") {
            filename.clone()
        } else {
            format!("{}/{}", base(&repo_url), filename.trim_start_matches("./").trim_start_matches('/'))
        };
        let response = client()?
            .get(&url)
            .send()
            .await
            .map_err(|e| CoreError::internal(format!("Download failed: {e}")))?;
        if !response.status().is_success() {
            return Err(CoreError::internal(format!("The repo answered {} for {filename}", response.status())));
        }
        let bytes = response.bytes().await.map_err(CoreError::internal)?;
        if !bytes.starts_with(b"!<arch>") {
            return Err(CoreError::internal("The repo didn't return a .deb (it may need a purchase or a login)."));
        }
        let name = filename.rsplit('/').next().unwrap_or("package.deb").to_string();
        let dest = PathBuf::from(dest_dir).join(name);
        std::fs::create_dir_all(dest.parent().unwrap_or(std::path::Path::new("."))).map_err(CoreError::internal)?;
        std::fs::write(&dest, &bytes).map_err(CoreError::internal)?;
        Ok(dest.display().to_string())
    }
}

/// Bundle IDs a tweak's filter plists target (empty when it has no filter,
/// which usually means it isn't an app tweak).
#[uniffi::export]
pub fn tweak_targets(deb_path: String) -> Result<Vec<String>, CoreError> {
    let bytes = std::fs::read(&deb_path).map_err(CoreError::internal)?;
    let files = crate::tweaks::deb_files(&bytes)?;
    let mut targets = Vec::new();
    for (path, data) in files {
        if !(path.contains("DynamicLibraries/") || path.contains("TweakInject/")) || !path.ends_with(".plist") {
            continue;
        }
        let Some(dict) = plist::Value::from_reader(std::io::Cursor::new(data)).ok().and_then(|v| v.into_dictionary())
        else {
            continue;
        };
        if let Some(filter) = dict.get("Filter").and_then(|f| f.as_dictionary()) {
            for key in ["Bundles", "Executables"] {
                for value in filter.get(key).and_then(|v| v.as_array()).into_iter().flatten() {
                    if let Some(s) = value.as_string() {
                        targets.push(s.to_string());
                    }
                }
            }
        }
    }
    targets.sort();
    targets.dedup();
    Ok(targets)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_stanzas() {
        let text = "Package: a.b\nName: A\nVersion: 1.0\nArchitecture: iphoneos-arm64\nFilename: debs/a.deb\nDepends: firmware (>= 15.0), mobilesubstrate | com.ex.libhooker, ws.hbang.common (>= 2.0)\nDescription: First line\n more\n\nPackage: a.b\nName: A\nVersion: 1.2\nArchitecture: iphoneos-arm64\nFilename: debs/a12.deb\n\nPackage: c\nVersion: 1\nArchitecture: iphoneos-arm\nFilename: c.deb\n\nPackage: d\nVersion: 1\nArchitecture: iphoneos-arm64\nTag: cydia::commercial\nFilename: d.deb\n";
        let (packages, skipped) = parse_packages(text);
        assert_eq!(skipped, 2);
        assert_eq!(packages.len(), 1);
        assert_eq!(packages[0].version, "1.2");
        let (first, _) = parse_packages(&text[..text.find("\n\nPackage: a.b\nName: A\nVersion: 1.2").unwrap()]);
        assert_eq!(first[0].depends, vec![vec!["firmware".to_string()], vec!["mobilesubstrate".into(), "com.ex.libhooker".into()], vec!["ws.hbang.common".into()]]);
        assert_eq!(first[0].description.as_deref(), Some("First line"));
        assert!(version_cmp("1.10", "1.9").is_gt());
    }

    #[test]
    #[ignore]
    fn live_repos() {
        let _ = rustls::crypto::ring::default_provider().install_default();
        let rt = tokio::runtime::Runtime::new().unwrap();
        for url in ["https://repo.chariz.com", "havoc.app", "https://poomsmart.github.io/repo"] {
            let index = rt.block_on(fetch(url.to_string())).unwrap();
            println!("{} {:?}: {} packages, {} skipped", index.url, index.name, index.packages.len(), index.skipped);
            assert!(!index.packages.is_empty());
        }
        let index = rt.block_on(fetch("https://poomsmart.github.io/repo".into())).unwrap();
        let pkg = index.packages.iter().find(|p| p.filename.ends_with(".deb") && p.size.unwrap_or(0) < 2_000_000).unwrap();
        let dir = std::env::temp_dir().join("signer-repo-test");
        let path = rt.block_on(download(index.url.clone(), pkg.filename.clone(), dir.display().to_string())).unwrap();
        println!("{} -> {path} targets {:?}", pkg.id, tweak_targets(path.clone()).unwrap());
    }
}
