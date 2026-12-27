#!/bin/sh
# Builds the test app of phase 0 for an iPhone, with the core that scripts/apple-core.sh built last: TEAM=... scripts/build-apple.sh
set -e
cd "$(dirname "$0")/../apple"
xcodegen generate --quiet
xcodebuild -project Koro.xcodeproj -scheme Probe -configuration Release -destination generic/platform=iOS \
    -derivedDataPath ../target/xcode DEVELOPMENT_TEAM="${TEAM:?}" -allowProvisioningUpdates -quiet build
