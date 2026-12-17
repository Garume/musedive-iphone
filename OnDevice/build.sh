#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ -f Config/local.env ]]; then . Config/local.env; fi
mode=${1:-build}
bundle=${ADVPILOT_BUNDLE_ID:-}
if [[ "$mode" != check ]]; then
    : "${bundle:?Set ADVPILOT_BUNDLE_ID in Config/local.env}"
    : "${ADVPILOT_DEVICE:?Set ADVPILOT_DEVICE}"
fi
case "$mode" in
stage) ADVPILOT_BUNDLE_ID="$bundle" exec bash Scripts/device.sh muse-stage ;;
build|check) ;;
*) echo "Usage: bash OnDevice/build.sh [check|build|stage]" >&2; exit 2 ;;
esac
bash OnDevice/prepare.sh
args=(-project .build/cell-use/MuseDiveLocal.xcodeproj -scheme MuseDiveLocal -configuration Debug
      -derivedDataPath "$PWD/build/Local" -skipMacroValidation)
if [[ "$mode" == check ]]; then
    xcodebuild "${args[@]}" -destination generic/platform=iOS CODE_SIGNING_ALLOWED=NO PROBE_BUNDLE_ID=org.example.musedive.local build
else
    : "${ADVPILOT_TEAM:?Set ADVPILOT_TEAM}"
    xcodebuild "${args[@]}" -destination "id=$ADVPILOT_DEVICE" -allowProvisioningUpdates \
        "PROBE_TEAM=$ADVPILOT_TEAM" "PROBE_BUNDLE_ID=$bundle" build
    xcrun devicectl device install app --device "$ADVPILOT_DEVICE" build/Local/Build/Products/Debug-iphoneos/MuseDiveLocal.app
fi
