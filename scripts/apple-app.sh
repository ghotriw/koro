#!/bin/sh
# Builds the app with the core that scripts/apple-core.sh built last: scripts/apple-app.sh [macos|ios|simulator]
# TEAM signs it for an iPhone. On the Mac it is signed ad hoc without one.
# ID=ghotriw.KoroCheck builds it as another app, with a library of its own, to try things in.
set -eu
[ "$#" -gt 0 ] || set -- macos
case "$#:$1" in
    1:macos|1:ios|1:simulator) ;;
    *) echo "Usage: $0 [macos|ios|simulator]" >&2; exit 2 ;;
esac
cd "$(dirname "$0")/../apple"
xcodegen generate --quiet
case $1 in
    macos) destination='generic/platform=macOS'; suffix= ;;
    ios) destination='generic/platform=iOS'; suffix=-iphoneos ;;
    simulator) destination='generic/platform=iOS Simulator'; suffix=-iphonesimulator ;;
esac
if [ "${KORO_UNSIGNED_IOS:-}" = 1 ] && [ "$1" = ios ]; then sign=CODE_SIGNING_ALLOWED=NO
elif [ -n "${TEAM:-}" ]; then sign="DEVELOPMENT_TEAM=${TEAM:-} -allowProvisioningUpdates"
else sign='CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=-'; fi
xcodebuild -project Koro.xcodeproj -scheme Koro -configuration Release -destination "$destination" \
    -derivedDataPath ../target/xcode \
    ${KORO_VERSION:+CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO} \
    ${KORO_VERSION:+MARKETING_VERSION=$KORO_VERSION} ${KORO_BUILD:+CURRENT_PROJECT_VERSION=$KORO_BUILD} \
    $sign ${ID:+PRODUCT_BUNDLE_IDENTIFIER=$ID} -quiet build
echo "${PWD%/apple}/target/xcode/Build/Products/Release$suffix/Koro.app"
