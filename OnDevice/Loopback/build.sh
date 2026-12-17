#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
out="$root/.build/loopback"
hub="$root/.build/cell-use/.build/devicehub"
export RUSTUP_TOOLCHAIN=1.95.0
export IPHONEOS_DEPLOYMENT_TARGET=27.0
mkdir -p "$out"
python3 "$hub/BuildSupport/bootstrap_idevice.py"
# One Rust static library avoids duplicate runtimes and C module-map outputs.
for target in aarch64-apple-ios aarch64-apple-ios-sim; do
    sdk=iphoneos
    if [[ "$target" == *-sim ]]; then sdk=iphonesimulator; fi
    SDKROOT=$(xcrun --sdk "$sdk" --show-sdk-path) \
        cargo build --locked --release --target "$target" --target-dir "$out/cargo" \
        --manifest-path "$root/OnDevice/Native/Cargo.toml"
    mkdir -p "$out/$target"
    cp "$out/cargo/$target/release/libmusedive_native.a" "$out/$target/libdevice_hub_ffi.a"
    xcrun nm -gU "$out/$target/libdevice_hub_ffi.a" > "$out/$target/symbols.txt"
    for symbol in start running pause resume stop; do
        rg -q " _md_loopback_${symbol}$" "$out/$target/symbols.txt"
    done
    minimum=-miphoneos-version-min=27.0
    if [[ "$target" == *-sim ]]; then minimum=-mios-simulator-version-min=27.0; fi
    xcrun --sdk "$sdk" clang -arch arm64 "$minimum" -Wall -Wextra -Werror \
        -I "$hub/Rust/DeviceHubFFI/include" "$root/OnDevice/Native/smoke.c" \
        "$out/$target/libdevice_hub_ffi.a" -o "$out/$target/native-smoke"
done
python3 "$root/OnDevice/Loopback/licenses.py"
output="$hub/Rust/Artifacts/DeviceHubFFI.xcframework"
mkdir -p "$(dirname "$output")"
# Only replace the generated framework; source and headers remain pinned upstream.
if [[ -d "$output" ]]; then rm -r "$output"; fi
xcodebuild -create-xcframework \
    -library "$out/aarch64-apple-ios/libdevice_hub_ffi.a" -headers "$hub/Rust/DeviceHubFFI/include" \
    -library "$out/aarch64-apple-ios-sim/libdevice_hub_ffi.a" -headers "$hub/Rust/DeviceHubFFI/include" \
    -output "$output"
bash "$hub/Scripts/verify-protocol-xcframework.sh" "$output"
