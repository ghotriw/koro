#!/bin/bash
# Run only after the build, with the unsigned APK as the sole input.
set -euo pipefail
: "${KORO_KEYSTORE:?}" "${KORO_KEY_ALIAS:?}" "${KORO_STORE_PASSWORD:?}" "${KORO_KEY_PASSWORD:?}"
[[ $# = 1 && $1 = *-unsigned.apk && -f $1 ]] || { echo "Expected one unsigned APK" >&2; exit 2; }
# release.yml checks out only this file for signing, so android-env.sh is unavailable.
export JAVA_HOME=${JAVA_HOME:-/opt/homebrew/opt/openjdk}
tools=${ANDROID_HOME:-$HOME/Library/Android/sdk}/build-tools/36.0.0
apk=${1%-unsigned.apk}.apk
"$tools/apksigner" sign --ks "$KORO_KEYSTORE" --ks-key-alias "$KORO_KEY_ALIAS" \
    --ks-pass env:KORO_STORE_PASSWORD --key-pass env:KORO_KEY_PASSWORD \
    --v4-signing-enabled false --out "$apk" "$1"
"$tools/apksigner" verify --print-certs "$apk"
"$tools/zipalign" -c -P 16 4 "$apk"
cd "$(dirname "$apk")"
asset=$(basename "$apk")
shasum -a 256 "$asset" > "$asset.sha256"
shasum -a 256 -c "$asset.sha256"
