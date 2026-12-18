//! App-owned, explicit, one-shot DDI installation on the existing authenticated tunnel.
use std::{ffi::{c_char, CStr}, path::PathBuf, sync::{Mutex, atomic::{AtomicI32, AtomicU64, Ordering}}, time::Duration};
use idevice::{provider::RsdProvider, rsd::RsdHandshake, services::cryptexd::{self, Cryptex1Assets, CryptexdClient, CryptexInstallRequest, CryptexdError}};
use sha2::{Digest, Sha256};
use idevice::{IdeviceError, ReadWrite, RsdService};
use crate::session::PublicFailure;
use crate::model::RemoteMode;

static DIRECTORY: Mutex<Option<PathBuf>> = Mutex::new(None);
// 0: idle, 1: armed, 2: checking/installing, 3: mounted, -1: failed.
static STATUS: AtomicI32 = AtomicI32::new(0);
// Numeric fields only: stage:u8, error category:u8, subcode:u16, OS error:u16.
// Never store protocol replies, paths, tickets, device identifiers or credentials.
struct PreparationProgress(AtomicU64);
static PROGRESS: PreparationProgress = PreparationProgress(AtomicU64::new(0));

impl PreparationProgress {
    fn begin(&self, stage: u8) { self.0.store(u64::from(stage), Ordering::Release); }
    fn fail(&self, error: &IdeviceError) {
        let stage = self.0.load(Ordering::Acquire) & 255;
        let os = match error { IdeviceError::Socket(e) => e.raw_os_error().unwrap_or(0), _ => 0 };
        self.0.store(stage | ((error.code() as u64 & 255) << 8)
            | ((error.sub_code() as u64 & 65535) << 16)
            | ((os as u64 & 65535) << 32), Ordering::Release);
    }
    async fn step<T>(&self, stage: u8,
        future: impl std::future::Future<Output = Result<T, IdeviceError>>
    ) -> Result<T, PublicFailure> {
        self.begin(stage);
        future.await.map_err(|error| {
            self.fail(&error);
            failure("ddi_install_failed", "Developer preparation failed; see the local stage and numeric error.")
        })
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn md_developer_image_diagnostic() -> u64 { PROGRESS.0.load(Ordering::Acquire) }

// Same personalization/install protocol as MIT idevice's cryptexd::install_ddi,
// with a stage boundary around each operation so failures survive UI teardown.
async fn install_assets(provider: &mut impl RsdProvider, handshake: &mut RsdHandshake,
                        assets: &Cryptex1Assets) -> Result<(), PublicFailure> {
    let chip = PROGRESS.step(3, async {
        CryptexdClient::<Box<dyn ReadWrite>>::connect_rsd(provider, handshake).await?
            .read_personalization_identifiers().await
    }).await?;
    let nonce = PROGRESS.step(4, async {
        CryptexdClient::<Box<dyn ReadWrite>>::connect_rsd(provider, handshake).await?
            .cryptex_nonce(assets.nonce_domain()?).await
    }).await?;
    let request = PROGRESS.step(5, async {
        let mut request = idevice::tss::TSSRequest::new();
        request.add_cryptex1_tags(&assets.build_identity, &chip, &nonce)?;
        Ok(request)
    }).await?;
    let response = PROGRESS.step(6, request.send()).await?;
    let im4m = PROGRESS.step(7, async {
        response.as_dictionary()
            .and_then(|r| r.get("Cryptex1,Ticket").or_else(|| r.get("ApImg4Ticket")))
            .and_then(|v| v.as_data()).filter(|data| !data.is_empty())
            .map(|data| data.to_vec())
            .ok_or_else(|| IdeviceError::Cryptexd(CryptexdError::MissingField("Cryptex1,Ticket")))
    }).await?;
    PROGRESS.step(8, async {
        CryptexdClient::<Box<dyn ReadWrite>>::connect_rsd(provider, handshake).await?
            .install(CryptexInstallRequest::new(assets.image.clone(), assets.trustcache.clone(),
                im4m, assets.info.clone(), assets.volumehash.clone(), assets.cryptex1_properties()?)).await
    }).await?;
    PROGRESS.step(9, async {
        cryptexd::installed_ddi(provider, handshake).await?
            .ok_or(IdeviceError::ImageNotMounted).map(|_| ())
    }).await
}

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
    PROGRESS.begin(0);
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
    PROGRESS.begin(1);
    let result = tokio::select! {
        biased;
        _ = cancel.changed() => {
            PROGRESS.fail(&IdeviceError::CanceledByUser);
            Err(failure("ddi_cancelled", "Developer image preparation was cancelled."))
        },
        result = tokio::time::timeout(Duration::from_secs(240), async {
            let path = tokio::task::spawn_blocking(move || verified_assets(directory)).await
                .map_err(|_| failure("ddi_files_invalid", "Developer file verification failed."))??;
            PROGRESS.begin(2);
            let manifest = plist::Value::from_file(path.join("BuildManifest.plist"))
                .map_err(|_| failure("ddi_manifest_invalid", "The developer manifest is invalid."))?;
            let supported = manifest.as_dictionary().and_then(|m| m.get("SupportedProductTypes"))
                .and_then(|v| v.as_array()).is_some_and(|values| values.iter().any(|v| v.as_string() == Some(product_type)));
            if !supported { return Err(failure("ddi_device_unsupported", "This iPhone model is not in the developer image manifest.")); }
            let assets = PROGRESS.step(2, Cryptex1Assets::load(path)).await?;
            install_assets(provider, handshake, &assets).await?;
            Ok(())
        }) => result.unwrap_or_else(|_| {
            PROGRESS.fail(&IdeviceError::Timeout);
            Err(failure("ddi_timeout", "Developer image preparation timed out."))
        }),
    };
    STATUS.store(if result.is_ok() { 3 } else { -1 }, Ordering::Release);
    result
}

#[cfg(test)]
mod tests {
    use super::*;
    #[tokio::test]
    async fn stage_errors_survive_without_retaining_private_error_text() {
        let progress = PreparationProgress(AtomicU64::new(0));
        let result = progress.step(6, async {
            Err::<(), _>(IdeviceError::Http("private-ticket-and-device-id".into()))
        }).await;
        assert!(result.is_err());
        assert_eq!(progress.0.load(Ordering::Acquire), 6 | (12 << 8));
        let result = progress.step(8, async {
            Err::<(), _>(IdeviceError::Socket(std::io::Error::from_raw_os_error(54)))
        }).await;
        assert!(result.is_err());
        assert_eq!(progress.0.load(Ordering::Acquire), 8 | (1 << 8) | (54 << 32));
        assert!(progress.step(9, async { Ok(()) }).await.is_ok());
        assert_eq!(progress.0.load(Ordering::Acquire), 9);
    }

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
