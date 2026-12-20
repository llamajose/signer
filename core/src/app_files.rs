//! Writes files into another installed app's Documents folder through
//! house_arrest, e.g. the pairing file SideStore or StikDebug read.

use idevice::afc::opcode::AfcFopenMode;
use idevice::house_arrest::HouseArrestClient;

/// Writes each `(path, bytes)` under the app's Documents, creating folders.
/// `path` is relative to Documents ("pairingFile.plist",
/// "SideStore/Documents/ALTPairingFile.mobiledevicepairing").
///
/// Apps that share their Documents (File Sharing) open directly; other apps
/// signed with a development certificate open through their whole container.
/// `connect` makes a fresh house_arrest connection for the second try.
pub async fn put_in_documents<F, Fut>(
    connect: F,
    bundle_id: &str,
    files: &[(String, Vec<u8>)],
    remove: &[String],
) -> Result<(), String>
where
    F: Fn() -> Fut,
    Fut: std::future::Future<Output = Result<HouseArrestClient, String>>,
{
    let mut afc = match connect().await?.vend_documents(bundle_id.to_string()).await {
        Ok(afc) => afc,
        Err(_) => connect().await?.vend_container(bundle_id.to_string()).await.map_err(|e| {
            let text = e.to_string();
            if text.contains("LookupFailed") {
                format!("{bundle_id} doesn't let other apps into its files, so Signer can't put the pairing file in it.")
            } else {
                format!("Couldn't open {bundle_id}'s files: {text}")
            }
        })?,
    };
    // Stale files the app would read before the new one (missing ones are fine).
    for path in remove {
        let _ = afc.remove(format!("/Documents/{}", path.trim_matches('/'))).await;
    }
    for (path, bytes) in files {
        let path = path.trim_matches('/');
        if let Some((folder, _)) = path.rsplit_once('/') {
            let _ = afc.mk_dir(format!("/Documents/{folder}")).await;
        }
        let mut file = afc
            .open(format!("/Documents/{path}"), AfcFopenMode::Wr)
            .await
            .map_err(|e| format!("Couldn't write {path}: {e}"))?;
        file.write_entire(bytes).await.map_err(|e| format!("Couldn't write {path}: {e}"))?;
        file.close().await.map_err(|e| format!("Couldn't write {path}: {e}"))?;
    }
    Ok(())
}
