#!/bin/sh
# Builds Probe with the existing core: scripts/probe/build-android.sh
set -eu
[ "$#" -eq 0 ] || { echo "Usage: $0" >&2; exit 2; }
cd "$(dirname "$0")/../.."
. scripts/android-env.sh
cd android
./gradlew --quiet :probe:assembleRelease
