#!/usr/bin/env bash
# Generate a separate app. The original Xcode project and the BLE firmware stay untouched.
set -euo pipefail
cd "$(dirname "$0")/.."
root="$PWD"
sdk="$root/.build/cell-use"
revision=61871a1df2ffe9850c13b599318b6c4e4292daee
if [[ ! -d "$sdk/.git" ]]; then
    git clone --no-checkout https://github.com/Raynan00/cell-use.git "$sdk"
    git -C "$sdk" checkout --detach "$revision"
fi
cd "$sdk"
[[ "$(git rev-parse HEAD)" == "$revision" ]] || { echo "Unexpected cell-use revision" >&2; exit 1; }
patch="$root/OnDevice/connection.patch"
if git apply --reverse --check "$patch" 2>/dev/null; then
    echo "LocalDevVPN adapter already applied"
else
    git apply --check "$patch"
    git apply "$patch"
fi
python3 "$root/OnDevice/project.py"
if [[ "${1:-}" == "--sources" ]]; then exit 0; fi
for tool in python3 rustup cargo rg xcodegen xcodebuild; do
    command -v "$tool" >/dev/null || { echo "Missing tool: $tool" >&2; exit 1; }
done
python3 Scripts/bootstrap.py
export RUSTUP_TOOLCHAIN=1.95.0
rustup toolchain install "$RUSTUP_TOOLCHAIN" --profile minimal
rustup target add --toolchain "$RUSTUP_TOOLCHAIN" aarch64-apple-ios aarch64-apple-ios-sim
bash .build/devicehub/Scripts/build-protocol-xcframework.sh
bash "$root/OnDevice/Loopback/build.sh"
xcodegen generate --spec MuseDiveLocal.yml
