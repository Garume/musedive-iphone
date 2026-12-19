# Native source provenance

The application combines DeviceHub and the WireGuard loopback in one Rust static library. It does not link a second idevice runtime or include Poki code.

## Fixed sources

- cell-use: `61871a1df2ffe9850c13b599318b6c4e4292daee` (Apache-2.0).
- DeviceHub: `1fcdfb0a6799b62f05625d0cbb359bec57256b94` (MIT), including cell-use's media/input probe changes.
- idevice base: `a64b8867815b3da17b5c927531bdba877e8456ef` (MIT), retaining DeviceHub's original reviewed patch.
- idevice cryptex backport: `49e95846aede47a819177fcd51fcfbf92f1087a1` (MIT). Source: https://github.com/jkcoxson/idevice/tree/49e95846aede47a819177fcd51fcfbf92f1087a1
- DDI mirror catalog: `doronz88/DeveloperDiskImage` at `a9ae4c1c47105d195d860badf04c0e2a835b99d8`, `PersonalizedImages/Xcode_iOS_DDI_Cryptex`, build `27B52`. Only filenames, sizes and SHA-256 values ship. Apple files are downloaded on explicit request; Apple personalization and device signature validation remain necessary.

The MIT copyright and license are bundled from DeviceHub's `Licenses/idevice-MIT.txt`. Poki is only a product-flow reference, not a source dependency.

## Backport and app changes

`idevice.patch` is a cumulative patch against the base revision. It retains DeviceHub's secret zeroization, HTTPS-only HTTP/TSS, sanitized logging and TSS response validation. From the newer MIT upstream it adds `services/cryptexd`, assets/errors, Darwin error descriptions, Cryptex1 TSS request construction and identity selection, RemoteXPC outbound file transfer/HTTP2 end-of-stream support, and stable RSD handshake identity. It does not upgrade all of idevice.

The HTTP reader completes chunked responses only after the zero chunk and the empty line ending the trailers, rather than waiting for TCP/TLS EOF. It rejects incomplete framing and propagates transport errors before completion; certificate validation and TLS error handling are unchanged. This follows [RFC 9112 section 7.1](https://www.rfc-editor.org/rfc/rfc9112.html#section-7.1) and avoids reading past a complete message into the [rustls EOF condition](https://docs.rs/rustls/latest/rustls/manual/_03_howto/index.html#unexpected-eof). Local TCP regression tests exercise the actual vendored client with an open connection, fragmented chunks, trailers, malformed/truncated replies and fixed-length replies.

`devicehub.patch` combines cell-use's probe changes with an explicit, one-shot developer-image preparation permission, manifest/device validation, bounded and cancellable installation, and a fresh RSD handshake after installation. `developer_services.rs` is the readable app-owned source for the matching file in that patch. `DDICatalog.json` is copied verbatim into the patch; changes must update both before publishing.

`bootstrap.py` checks the pinned DeviceHub commit, the patch digest, and the exact contents of each changed file. Unknown local edits fail without overwrite. The upstream idevice bootstrap then checks the cumulative patch and full resulting source tree digest. These are content checks, not a claim that tests prove on-device behavior.

The `md_developer_image_*` C functions are declared alongside the app's loopback C interface. Configuration copies the path, consumes permission once and never persists or logs it. Installation is bounded to 240 seconds and the owning connection can cancel it. App input is disabled during preparation. Small file hashing already dispatched to a blocking worker may finish after cancellation, but that worker cannot install anything or send input.

The numeric diagnostic packs stage (bits 0–7), error category (8–15), subcode (16–31), OS error (32–47) and a stable app-defined IO kind (48–55). IO kinds distinguish unexpected EOF (1), invalid data (2), timeout (3), reset (4), aborted (5), refused (6), not connected (7), broken pipe (8), unavailable address (9), permission denied (10), other (11), and unclassified (255). Free-form error text, tickets and identifiers never enter this diagnostic.

## Checks

```sh
python3 OnDevice/Native/bootstrap.py
cargo +1.95.0 test --locked --manifest-path OnDevice/Native/Cargo.toml -p device-hub-ffi -p musedive-loopback
```

The iOS build links every public C entry point from the single archive and checks the generated XCFramework. Physical iPhone installation and operation remain unverified until recorded with the device, OS and signing method.
