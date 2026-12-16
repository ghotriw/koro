#!/bin/bash
set -e

PLATFORM=${1:-all}
mkdir -p dist

# Optional overrides, used by the release workflow:
#   KORO_VERSION=1.2.0  CFBundleShortVersionString, three numbers only (default: MARKETING_VERSION)
#   KORO_BUILD=123      CFBundleVersion (default: CURRENT_PROJECT_VERSION in the project)
#   KORO_ADHOC_SIGN=1   sign the Mac app ad hoc instead of with the development team
BUILD_SETTINGS=()
# On CI, build only with the versions pinned in Package.resolved.
[[ -n "${CI:-}" ]] && BUILD_SETTINGS+=(-disableAutomaticPackageResolution)
[[ -n "${KORO_VERSION:-}" ]] && BUILD_SETTINGS+=("MARKETING_VERSION=$KORO_VERSION")
[[ -n "${KORO_BUILD:-}" ]] && BUILD_SETTINGS+=("CURRENT_PROJECT_VERSION=$KORO_BUILD")
MAC_SIGN_SETTINGS=()
[[ "${KORO_ADHOC_SIGN:-}" == 1 ]] && MAC_SIGN_SETTINGS=(CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM=)

build_ios() {
    echo "📦 Building Koro.ipa for iOS..."
    rm -rf build/Build/Products/Release-iphoneos dist/Koro.ipa dist/Payload
    xcodebuild -project Koro.xcodeproj \
               -scheme Koro \
               -destination 'generic/platform=iOS' \
               -configuration Release \
               -derivedDataPath ./build \
               CODE_SIGNING_ALLOWED=NO \
               ${BUILD_SETTINGS[@]+"${BUILD_SETTINGS[@]}"} \
               build -quiet

    mkdir -p dist/Payload
    cp -R ./build/Build/Products/Release-iphoneos/Koro.app dist/Payload/
    (cd dist && zip -qr Koro.ipa Payload && rm -rf Payload)
    echo "✅ Built: dist/Koro.ipa"
}

build_mac() (
    echo "🍏 Building Koro.app for macOS..."
    xcodebuild -project Koro.xcodeproj \
               -scheme Koro \
               -destination 'platform=macOS' \
               -configuration Release \
               -derivedDataPath ./build \
               ${BUILD_SETTINGS[@]+"${BUILD_SETTINGS[@]}"} \
               ${MAC_SIGN_SETTINGS[@]+"${MAC_SIGN_SETTINGS[@]}"} \
               build -quiet

    # Stage on the destination volume so a failed build or copy leaves the last app intact.
    stage=$(mktemp -d dist/.koro.XXXXXX)
    trap 'if [[ -e "$stage/previous.app" && ! -e dist/Koro.app ]]; then
              mv "$stage/previous.app" dist/Koro.app || exit 1
          fi
          rm -rf "$stage"' EXIT
    ditto build/Build/Products/Release/Koro.app "$stage/Koro.app"
    test -x "$stage/Koro.app/Contents/MacOS/Koro"
    if [[ -e dist/Koro.app ]]; then
        mv dist/Koro.app "$stage/previous.app"
    fi
    mv "$stage/Koro.app" dist/Koro.app
    echo "✅ Built: dist/Koro.app"
)

case "$PLATFORM" in
    ios)
        build_ios
        ;;
    mac)
        build_mac
        ;;
    all)
        build_ios
        build_mac
        ;;
    *)
        echo "Usage: ./build.sh [ios|mac|all]"
        exit 1
        ;;
esac
