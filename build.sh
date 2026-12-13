#!/bin/bash
set -e

PLATFORM=${1:-all}
mkdir -p dist

build_ios() {
    echo "📦 Building Koro.ipa for iOS..."
    rm -rf build/Build/Products/Release-iphoneos dist/Koro.ipa dist/Payload
    xcodebuild -project Koro.xcodeproj \
               -scheme Koro \
               -destination 'generic/platform=iOS' \
               -configuration Release \
               -derivedDataPath ./build \
               CODE_SIGNING_ALLOWED=NO \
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
