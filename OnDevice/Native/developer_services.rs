//! App-owned, explicit, one-shot DDI installation on the existing authenticated tunnel.
use std::{ffi::{c_char, CStr}, path::PathBuf, sync::{Mutex, atomic::{AtomicI32, Ordering}}, time::Duration};
use idevice::{provider::RsdProvider, rsd::RsdHandshake, services::cryptexd::{self, Cryptex1Assets}};
use sha2::{Digest, Sha256};
use crate::session::PublicFailure;
use crate::model::RemoteMode;

static DIRECTORY: Mutex<Option<PathBuf>> = Mutex::new(None);
// 0: idle, 1: armed, 2: checking/installing, 3: mounted, -1: failed.
static STATUS: AtomicI32 = AtomicI32::new(0);

/// The caller must own a NUL-terminated UTF-8 path for the duration of this call.
/// A null path disarms the next connection. No path is persisted or logged.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn md_developer_image_set_directory(path: *const c_char) -> i32 {
    let Ok(mut slot) = DIRECTORY.lock() else { return 0; };
    if path.is_null() { *slot = None; return 1; }
    let Ok(path) = (unsafe { CStr::from_ptr(path) }).to_str() else { return 0; };
    let path = PathBuf::from(path);
    if !path.is_absolute() || !path.is_dir() { return 0; }
    *slot = Some(path);
    STATUS.store(1, Ordering::Release);
    1
}

/// Returns the current preparation phase without exposing device identifiers.
#[unsafe(no_mangle)]
pub extern "C" fn md_developer_image_status() -> i32 { STATUS.load(Ordering::Acquire) }

pub(crate) fn take_directory(mode: &RemoteMode) -> Option<PathBuf> {
    // Discovery authenticates the saved pairing but never installs anything.
    // Its background probes must leave the user's permission for the real session.
    if matches!(mode, RemoteMode::PairVerify) { return None; }
    DIRECTORY.lock().ok()?.take()
}

fn failure(code: &'static str, message: &'static str) -> PublicFailure {
    PublicFailure::new(code, "developer_readiness", true, message)
}

fn verified_assets(path: PathBuf) -> Result<PathBuf, PublicFailure> {
    #[derive(serde::Deserialize)] struct Catalog { files: Vec<File> }
    #[derive(serde::Deserialize)] struct File { name: String, size: u64, sha256: String }
    let catalog: Catalog = serde_json::from_str(include_str!("musedive_ddi_catalog.json"))
        .map_err(|_| failure("ddi_catalog_invalid", "The bundled DDI catalog is invalid."))?;
    for entry in catalog.files {
        if entry.name.contains('/') || entry.name.contains("..") {
            return Err(failure("ddi_catalog_invalid", "Invalid DDI path."));
        }
        verify_file(&path.join(&entry.name), entry.size, &entry.sha256)?;
    }
    Ok(path)
}

fn verify_file(file: &std::path::Path, size: u64, digest: &str) -> Result<(), PublicFailure> {
    let metadata = std::fs::symlink_metadata(file)
        .map_err(|_| failure("ddi_files_missing", "Download the developer files again."))?;
    if !metadata.is_file() || metadata.len() != size {
        return Err(failure("ddi_files_invalid", "Developer file size differs from the catalog."));
    }
    let mut source = std::fs::File::open(file)
        .map_err(|_| failure("ddi_files_missing", "Cannot read a developer file."))?;
    let mut hash = Sha256::new();
    std::io::copy(&mut source, &mut hash)
        .map_err(|_| failure("ddi_files_invalid", "Cannot verify a developer file."))?;
    if format!("{:x}", hash.finalize()) != digest {
        return Err(failure("ddi_files_invalid", "Developer file digest differs from the catalog."));
    }
    Ok(())
}

pub(crate) async fn install(provider: &mut impl RsdProvider, handshake: &mut RsdHandshake,
                           directory: PathBuf, product_type: &str, mut cancel: tokio::sync::watch::Receiver<bool>) -> Result<(), PublicFailure> {
    STATUS.store(2, Ordering::Release);
    let result = tokio::select! {
        biased;
        _ = cancel.changed() => Err(failure("ddi_cancelled", "Developer image preparation was cancelled.")),
        result = tokio::time::timeout(Duration::from_secs(240), async {
            let path = tokio::task::spawn_blocking(move || verified_assets(directory)).await
                .map_err(|_| failure("ddi_files_invalid", "Developer file verification failed."))??;
            let manifest = plist::Value::from_file(path.join("BuildManifest.plist"))
                .map_err(|_| failure("ddi_manifest_invalid", "The developer manifest is invalid."))?;
            let supported = manifest.as_dictionary().and_then(|m| m.get("SupportedProductTypes"))
                .and_then(|v| v.as_array()).is_some_and(|values| values.iter().any(|v| v.as_string() == Some(product_type)));
            if !supported { return Err(failure("ddi_device_unsupported", "This iPhone model is not in the developer image manifest.")); }
            let assets = Cryptex1Assets::load(path).await
                .map_err(|_| failure("ddi_manifest_invalid", "The developer manifest is incompatible."))?;
            cryptexd::install_ddi(provider, handshake, &assets).await
                .map_err(|_| failure("ddi_install_failed", "Apple signing or device installation failed. Check the connection and compatibility."))?;
            Ok(())
        }) => result.unwrap_or_else(|_| Err(failure("ddi_timeout", "Developer image preparation timed out."))),
    };
    STATUS.store(if result.is_ok() { 3 } else { -1 }, Ordering::Release);
    result
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn incomplete_tampered_and_symlinked_files_are_rejected() {
        let dir = std::env::temp_dir().join(uuid::Uuid::new_v4().to_string());
        std::fs::create_dir(&dir).unwrap();
        let file = dir.join("image");
        let hash = format!("{:x}", Sha256::digest(b"abc"));
        assert!(verify_file(&file, 3, &hash).is_err());
        std::fs::write(&file, b"ab").unwrap();
        assert!(verify_file(&file, 3, &hash).is_err());
        std::fs::write(&file, b"abd").unwrap();
        assert!(verify_file(&file, 3, &hash).is_err());
        std::fs::write(&file, b"abc").unwrap();
        assert!(verify_file(&file, 3, &hash).is_ok());
        #[cfg(unix)] {
            let link = dir.join("link");
            std::os::unix::fs::symlink(&file, &link).unwrap();
            assert!(verify_file(&link, 3, &hash).is_err());
        }
        assert!(verified_assets(dir.clone()).is_err());
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn preparation_permission_is_one_shot_and_can_be_revoked() {
        let path = std::ffi::CString::new(std::env::temp_dir().to_str().unwrap()).unwrap();
        unsafe { assert_eq!(md_developer_image_set_directory(path.as_ptr()), 1); }
        assert!(take_directory(&RemoteMode::PairVerify).is_none());
        assert!(take_directory(&RemoteMode::PairVerify).is_none());
        assert_eq!(md_developer_image_status(), 1);
        assert!(take_directory(&RemoteMode::ScreenshotProbe).is_some());
        assert!(take_directory(&RemoteMode::ScreenshotProbe).is_none());
        unsafe {
            assert_eq!(md_developer_image_set_directory(path.as_ptr()), 1);
            assert_eq!(md_developer_image_set_directory(std::ptr::null()), 1);
        }
        assert!(take_directory(&RemoteMode::ScreenshotProbe).is_none());
    }
}
