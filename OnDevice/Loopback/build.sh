#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
out="$root/.build/loopback"
export RUSTUP_TOOLCHAIN=1.95.0
export IPHONEOS_DEPLOYMENT_TARGET=27.0
mkdir -p "$out"
for target in aarch64-apple-ios aarch64-apple-ios-sim; do
    cargo build --locked --release --target "$target" --target-dir "$out/cargo" \
        --manifest-path "$root/OnDevice/Loopback/Cargo.toml"
done
python3 "$root/OnDevice/Loopback/licenses.py"
# Static XCFramework header directories share a build-products directory.
# DeviceHub already uses "include"; give this library its own header directory.
headers="$out/MuseLoopbackHeaders"
mkdir -p "$headers"
cp "$root/OnDevice/Loopback/include/MuseLoopback.h" "$root/OnDevice/Loopback/include/module.modulemap" "$headers/"
# This is our generated output, never a source or user-provided framework.
if [[ -d "$out/MuseLoopback.xcframework" ]]; then rm -r "$out/MuseLoopback.xcframework"; fi
xcodebuild -create-xcframework \
    -library "$out/cargo/aarch64-apple-ios/release/libmusedive_loopback.a" -headers "$headers" \
    -library "$out/cargo/aarch64-apple-ios-sim/release/libmusedive_loopback.a" -headers "$headers" \
    -output "$out/MuseLoopback.xcframework"
