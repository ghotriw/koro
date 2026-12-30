#!/bin/sh
# Builds Probe with the existing core: TEAM=... scripts/probe/build-apple.sh
set -eu
[ "$#" -eq 0 ] || { echo "Usage: $0" >&2; exit 2; }
cd "$(dirname "$0")/../../apple"
xcodegen generate --quiet
xcodebuild -project Koro.xcodeproj -scheme Probe -configuration Release -destination generic/platform=iOS \
    -derivedDataPath ../target/xcode DEVELOPMENT_TEAM="${TEAM:?}" -allowProvisioningUpdates -quiet build
