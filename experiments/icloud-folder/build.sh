#!/bin/bash
# ./build.sh ios|mac [build number]   APP_SCOPE=1 adds the bookmarks.app-scope entitlement to the Mac app.
# The IPA is unsigned and the Mac app is signed ad hoc, as Koro's releases are.
set -euo pipefail
cd "$(dirname "$0")"
PLATFORM=${1:-}
BUILD=${2:-1}
# Kept when up to date, so that builds can run at the same time.
[[ FolderProbe.xcodeproj -nt project.yml && FolderProbe.xcodeproj -nt Sources ]] || xcodegen generate --quiet
mkdir -p dist
common=(-project FolderProbe.xcodeproj -scheme FolderProbe -configuration Release -derivedDataPath "build/$PLATFORM-$BUILD"
    "CURRENT_PROJECT_VERSION=$BUILD" -quiet)
case "$PLATFORM" in
    ios)
        xcodebuild "${common[@]}" -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build
        stage=$(mktemp -d dist/ios.XXXXXX)
        rm -f "dist/FolderProbe-$BUILD.ipa"
        mkdir "$stage/Payload"
        cp -R "build/ios-$BUILD/Build/Products/Release-iphoneos/FolderProbe.app" "$stage/Payload/"
        (cd "$stage" && zip -qr "../FolderProbe-$BUILD.ipa" Payload)
        rm -rf "$stage"
        echo "dist/FolderProbe-$BUILD.ipa"
        ;;
    mac)
        extra=()
        [[ "${APP_SCOPE:-}" == 1 ]] && extra=(CODE_SIGN_ENTITLEMENTS=AppScope.entitlements)
        xcodebuild "${common[@]}" -destination 'generic/platform=macOS' CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- \
            DEVELOPMENT_TEAM= ${extra[@]+"${extra[@]}"} build
        rm -rf "dist/mac-$BUILD"
        mkdir "dist/mac-$BUILD"
        ditto "build/mac-$BUILD/Build/Products/Release/FolderProbe.app" "dist/mac-$BUILD/FolderProbe.app"
        echo "dist/mac-$BUILD/FolderProbe.app"
        ;;
    *)
        echo "Usage: ./build.sh ios|mac [build number]" >&2
        exit 1
        ;;
esac
