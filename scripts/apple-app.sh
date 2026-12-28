#!/bin/sh
# Builds the app with the core that scripts/apple-core.sh built last: scripts/apple-app.sh macos|ios|simulator
# TEAM signs it for an iPhone. On the Mac it is signed ad hoc without one.
# ID=ghotriw.KoroCheck builds it as another app, with a library of its own, to try things in.
set -e
cd "$(dirname "$0")/../apple"
xcodegen generate --quiet
case ${1:-macos} in
    macos) destination='generic/platform=macOS' ;;
    ios) destination='generic/platform=iOS' ;;
    simulator) destination='generic/platform=iOS Simulator' ;;
esac
if [ -n "$TEAM" ]; then sign="DEVELOPMENT_TEAM=$TEAM -allowProvisioningUpdates"
else sign='CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=-'; fi
xcodebuild -project Koro.xcodeproj -scheme Koro -configuration Release -destination "$destination" \
    -derivedDataPath ../target/xcode \
    $sign ${ID:+PRODUCT_BUNDLE_IDENTIFIER=$ID} -quiet build
