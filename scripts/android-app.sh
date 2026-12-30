#!/bin/sh
# Builds the app with the core from scripts/android-core.sh.
set -eu
[ "$#" -eq 0 ] || { echo "Usage: $0" >&2; exit 2; }
cd "$(dirname "$0")/.."
. scripts/android-env.sh
(cd android && ./gradlew --quiet :app:assembleRelease)
suffix=
if [ "${KORO_UNSIGNED_APK:-}" = 1 ]; then suffix=-unsigned; fi
apk=$PWD/android/app/build/outputs/apk/release/app-release$suffix.apk
[ -f "$apk" ] || { echo "Missing APK: $apk" >&2; exit 1; }
echo "$apk"
