#!/bin/bash
# Build from a tag at HEAD. An explicit version is for a rehearsal without a tag.
set -euo pipefail
cd "$(dirname "$0")/.."
case ${1:-} in
    macos|ios|android) platform=$1 ;;
    *) echo "Usage: scripts/release.sh macos|ios|android [vX.Y.Z[-beta.N]]" >&2; exit 2 ;;
esac
[[ $(git rev-parse --is-shallow-repository) = false ]] || { echo "Full Git history required" >&2; exit 1; }
tag=${2:-$(git describe --tags --exact-match --match 'v[0-9]*' HEAD)}
[[ $tag =~ ^v([0-9]+\.[0-9]+\.[0-9]+)(-beta\.[0-9]+)?$ ]] || { echo "Invalid version: $tag" >&2; exit 2; }
KORO_VERSION=${BASH_REMATCH[1]}
status=$(git status --porcelain --untracked-files=all)
[[ -z $status ]] || { echo "Commit or stash changes before building a release" >&2; exit 1; }
KORO_BUILD=$(git rev-list --count HEAD)
export KORO_VERSION KORO_BUILD
name=Koro-${tag#v}-$platform
out=$PWD/target/release-apps/$name
mkdir -p "$out"
echo "$name (build $KORO_BUILD)"
if [[ $platform = android ]]; then
    unset KORO_KEYSTORE KORO_KEY_ALIAS KORO_STORE_PASSWORD KORO_KEY_PASSWORD KEYSTORE_BASE64
    export KORO_UNSIGNED_APK=1
    export JAVA_HOME=${JAVA_HOME:-/opt/homebrew/opt/openjdk}
    export ANDROID_HOME=${ANDROID_HOME:-$HOME/Library/Android/sdk}
    tools=$ANDROID_HOME/build-tools/36.0.0
    export KORO_VERSION=${tag#v}
    scripts/build-android.sh
    apk=android/app/build/outputs/apk/release/app-release-unsigned.apk
    if "$tools/apksigner" verify "$apk" 2>/dev/null; then echo "Expected unsigned APK" >&2; exit 1; fi
    badging=$("$tools/aapt" dump badging "$apk")
    grep -F "package: name='io.github.ghotriw.koro' versionCode='$KORO_BUILD' versionName='$KORO_VERSION'" <<<"$badging"
    grep -F "native-code: 'arm64-v8a'" <<<"$badging"
    cp target/aarch64-linux-android/release/libkoro.so "$out/$name.so"
    asset=$name-unsigned.apk
    cp "$apk" "$out/$asset"
else
    unset TEAM ID
    export KORO_UNSIGNED_IOS=1
    scripts/apple-core.sh "$platform"
    scripts/apple-app.sh "$platform"
    product=target/xcode/Build/Products/Release
    [[ $platform = macos ]] || product=$product-iphoneos
    app=$product/Koro.app
    if [[ $platform = macos ]]; then
        plist=$app/Contents/Info.plist
        binary=$app/Contents/MacOS/Koro
        codesign --verify --deep --strict "$app"
        entitlements=$(codesign --display --entitlements - --xml "$app" | plutil -convert json -o - -)
        if [[ $entitlements = *'"com.apple.security.get-task-allow":true'* ]]; then
            echo "Debugger attachment is enabled" >&2
            exit 1
        fi
    else
        plist=$app/Info.plist
        binary=$app/Koro
        if codesign -d "$app" 2>/dev/null; then echo "Unexpected iOS signature" >&2; exit 1; fi
    fi
    [[ $(plutil -extract CFBundleShortVersionString raw "$plist") = "$KORO_VERSION" ]]
    [[ $(plutil -extract CFBundleVersion raw "$plist") = "$KORO_BUILD" ]]
    [[ $(plutil -extract CFBundleIdentifier raw "$plist") = ghotriw.Koro ]]
    xcrun lipo -verify_arch arm64 "$binary"
    ditto -c -k --norsrc --keepParent "$app.dSYM" "$out/$name.dSYM.zip"
    if [[ $platform = macos ]]; then
        asset=$name.zip
        ditto -c -k --norsrc --keepParent "$app" "$out/$asset"
    else
        temp=$(mktemp -d)
        trap 'rm -rf "$temp"' EXIT
        ditto "$app" "$temp/Payload/Koro.app"
        asset=$name.ipa
        ditto -c -k --norsrc --keepParent "$temp/Payload" "$out/$asset"
    fi
fi
(cd "$out" && shasum -a 256 "$asset" > "$asset.sha256" && shasum -a 256 -c "$asset.sha256")
echo "$out/$asset"
