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
// Numeric fields only: stage:u8, category:u8, subcode:u16, OS error:u16, IO kind:u8.
// Never store protocol replies, paths, tickets, device identifiers or credentials.
struct PreparationProgress(AtomicU64);
static PROGRESS: PreparationProgress = PreparationProgress(AtomicU64::new(0));

impl PreparationProgress {
    fn begin(&self, stage: u8) { self.0.store(u64::from(stage), Ordering::Release); }
    fn fail(&self, error: &IdeviceError) {
        let stage = self.0.load(Ordering::Acquire) & 255;
        let os = match error { IdeviceError::Socket(e) => e.raw_os_error().unwrap_or(0), _ => 0 };
        let io_kind = match error { IdeviceError::Socket(e) => socket_kind_code(e.kind()), _ => 0 };
        self.0.store(stage | ((error.code() as u64 & 255) << 8)
            | ((error.sub_code() as u64 & 65535) << 16)
            | ((os as u64 & 65535) << 32) | (u64::from(io_kind) << 48), Ordering::Release);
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

// Stable app-owned numbers, never Rust enum discriminants or free-form text.
fn socket_kind_code(kind: std::io::ErrorKind) -> u8 {
    use std::io::ErrorKind::*;
    match kind {
        UnexpectedEof => 1, InvalidData => 2, TimedOut => 3,
        ConnectionReset => 4, ConnectionAborted => 5, ConnectionRefused => 6,
        NotConnected => 7, BrokenPipe => 8, AddrNotAvailable => 9,
        PermissionDenied => 10, Other => 11, _ => 255,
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
        assert_eq!(progress.0.load(Ordering::Acquire) & ((1 << 48) - 1), 8 | (1 << 8) | (54 << 32));
        assert!(progress.step(9, async { Ok(()) }).await.is_ok());
        assert_eq!(progress.0.load(Ordering::Acquire), 9);
    }

    #[test]
    fn socket_kind_survives_without_an_os_error_number() {
        let progress = PreparationProgress(AtomicU64::new(6));
        progress.fail(&IdeviceError::Socket(std::io::Error::new(
            std::io::ErrorKind::UnexpectedEof, "private response details")));
        assert_eq!(progress.0.load(Ordering::Acquire), 6 | (1 << 8) | (1 << 48));
        assert_eq!(socket_kind_code(std::io::ErrorKind::InvalidData), 2);
        assert_eq!(socket_kind_code(std::io::ErrorKind::TimedOut), 3);
    }

    #[test]
    fn tls_certificate_failures_keep_numeric_reasons() {
        use rustls::{Error, CertificateError};
        for (certificate_error, code) in [
            (CertificateError::UnknownIssuer, 1001),
            (CertificateError::Expired, 1002),
            (CertificateError::NotValidYet, 1003),
            (CertificateError::NotValidForName, 1004),
            (CertificateError::Revoked, 1005),
        ] {
            let error = IdeviceError::Socket(std::io::Error::new(
                std::io::ErrorKind::InvalidData, Error::InvalidCertificate(certificate_error)));
            let progress = PreparationProgress(AtomicU64::new(6));
            progress.fail(&error);
            assert_eq!(progress.0.load(Ordering::Acquire),
                6 | (1 << 8) | ((code as u64) << 16) | (2 << 48));
        }
        assert_eq!(IdeviceError::Rustls(Error::NoCertificatesPresented).sub_code(), 1006);
        assert_eq!(IdeviceError::Rustls(Error::General("private-details".into())).sub_code(), 1007);
        let error = IdeviceError::Socket(std::io::Error::new(
            std::io::ErrorKind::InvalidData, "private-details"));
        assert_eq!(error.sub_code(), 0);
    }

    #[test]
    fn apple_root_is_trusted_only_for_the_signing_host() {
        use rustls::pki_types::{CertificateDer, pem::PemObject};
        let certificate = CertificateDer::from_pem_slice(include_bytes!(
            "../../../Vendor/idevice/idevice/src/apple-root-ca.pem")).unwrap();
        assert_eq!(format!("{:x}", Sha256::digest(certificate.as_ref())),
            "b0b1730ecbc7ff4505142c49f1295e6eda6bcaed7e2c68c5be91b5a11001f024");
        let mut apple = rustls::RootCertStore::empty();
        apple.add(certificate).unwrap();
        for host in ["gs.apple.com", "GS.APPLE.COM"] {
            assert!(idevice::http::tls_root_store(host).unwrap().roots.contains(&apple.roots[0]),
                "Apple signing endpoint must trust the official Apple root");
        }
        for host in ["example.com", "gs.apple.com.example.com", "evilgs.apple.com", "apple.com"] {
            assert!(!idevice::http::tls_root_store(host).unwrap().roots.contains(&apple.roots[0]));
        }
    }

    #[tokio::test]
    #[ignore = "contacts the public Apple signing endpoint; no device data is sent"]
    async fn apple_signing_https_probe() {
        let reply = tokio::time::timeout(Duration::from_secs(30),
            idevice::http::HttpRequest::get("https://gs.apple.com/TSS/controller?action=2")
                .https_only().send()).await.expect("Apple signing HTTPS probe timed out");
        match reply {
            Ok(reply) => assert!((100..600).contains(&reply.status)),
            Err(error) => panic!("Apple signing HTTPS probe failed: category={}, subcode={}",
                error.code(), error.sub_code()),
        }
    }

    // Exercise the actual vendored HTTP client through a local server. Keeping
    // the socket open proves completion follows HTTP framing, not TCP EOF.
    async fn http_reply(reply: Vec<u8>, keep_open: bool, fragmented: bool)
        -> Result<idevice::http::HttpResponse, IdeviceError>
    {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let server = tokio::spawn(async move {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut request = Vec::new();
            while !request.windows(4).any(|part| part == b"\r\n\r\n") {
                let mut bytes = [0u8; 1024];
                let count = socket.read(&mut bytes).await.unwrap();
                assert!(count > 0 && request.len() < 8192);
                request.extend_from_slice(&bytes[..count]);
            }
            if fragmented {
                for byte in reply { socket.write_all(&[byte]).await.unwrap(); tokio::task::yield_now().await; }
            } else { socket.write_all(&reply).await.unwrap(); }
            if keep_open { std::future::pending::<()>().await; }
        });
        let result = tokio::time::timeout(Duration::from_secs(2),
            idevice::http::HttpRequest::get(format!("http://{address}/fixture")).send()).await;
        server.abort();
        result.expect("HTTP reply must complete without waiting for socket closure")
    }

    #[tokio::test]
    async fn chunked_response_finishes_before_socket_close() {
        let reply = b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n4\r\nWiki\r\n5\r\npedia\r\n0\r\n\r\n";
        assert_eq!(http_reply(reply.to_vec(), true, false).await.unwrap().body, b"Wikipedia");
    }

    #[tokio::test]
    async fn fragmented_chunks_extensions_and_trailers_are_consumed() {
        let reply = b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3 \t; name=value\r\nabc\r\n0 \t; done=yes\r\nX-Status: complete\r\n\r\n";
        assert_eq!(http_reply(reply.to_vec(), true, true).await.unwrap().body, b"abc");
    }

    #[tokio::test]
    async fn truncated_and_malformed_chunked_responses_are_rejected() {
        for body in [b"3\r\nab".as_slice(), b"3\r\nabc\r\n", b"0\r\n",
                     b"0\r\nX-Status: incomplete\r\n", b"3\r\nabcXX0\r\n\r\n",
                     b"FFFFFFFFFFFFFFFF\r\n", b"0\r\ninvalid-trailer\r\n\r\n"] {
            let mut reply = b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n".to_vec();
            reply.extend_from_slice(body);
            assert!(http_reply(reply, false, false).await.is_err());
        }
    }

    #[tokio::test]
    async fn fixed_length_responses_keep_their_completion_and_truncation_checks() {
        let valid = b"HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nabc";
        assert_eq!(http_reply(valid.to_vec(), true, false).await.unwrap().body, b"abc");
        let short = b"HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\nabc";
        assert!(http_reply(short.to_vec(), false, false).await.is_err());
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
