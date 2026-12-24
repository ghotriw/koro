#!/bin/bash
# Build ESpeakNG.xcframework from the pinned eSpeak-NG source, for iPhone, the iOS Simulator and the Mac,
# all on Apple silicon. Needs Xcode and CMake.
# Usage: Tools/ESpeakNG/build.sh in Koro, which downloads the source, or ./build.sh in the published source
# archive, which carries it and needs no network.
# Output, in .tmp/espeak-ng or in the folder of the archive:
#   ESpeakNG.xcframework
#   ESpeakNG.xcframework.zip   the same for a GitHub release, with its checksum for Package.swift
#   ESpeakNG-source.tar.gz     the source archive, which GPL-3.0 asks to publish next to it (only in Koro)
# The same Xcode gives the same bytes on every run.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)

ESPEAK_URL=https://github.com/espeak-ng/espeak-ng.git
ESPEAK_VERSION=1.52.0
ESPEAK_DESCRIPTION=1.52.0-47-g3a04c042 # git describe --tags
# A commit after the release. The release compiles some dictionaries differently on every run,
# and has buffer overflows fixed since. Later commits change the Russian dictionary.
ESPEAK_COMMIT=3a04c042e65b3ad994a3f55f713ca3ba42b322fe
IOS_TARGET=18.2 # as in Packages/SpeechAlignment/Package.swift
MACOS_TARGET=15.0

if [ -d "$here/source" ]; then
    work=$here
else
    work=$(cd "$here/../.." && pwd)/.tmp/espeak-ng
fi
src="$work/source"
out="$work/ESpeakNG.xcframework"
jobs=$(sysctl -n hw.ncpu)

if [ "$work" != "$here" ]; then
    if [ "$(git -C "$src" rev-parse HEAD 2>/dev/null || true)" != "$ESPEAK_COMMIT" ]; then
        rm -rf "$src"
        git init --quiet "$src"
        git -C "$src" fetch --quiet --depth 1 "$ESPEAK_URL" "$ESPEAK_COMMIT"
        git -C "$src" -c advice.detachedHead=false checkout --quiet FETCH_HEAD
    fi
    if [ -n "$(git -C "$src" status --porcelain --ignored)" ]; then
        echo "$src was changed: remove it and run this again." >&2
        exit 1
    fi
fi

# Koro reads the samples itself, so there is no audio output and no Sonic, which only speeds speech up.
# Naming the Sonic paths keeps CMake from downloading it.
# The iOS SDK has an unrelated CarbonCore <endian.h>, so <sys/endian.h> is included first.
# Its limit of 160 bytes for the path of the data is too short for an app in DerivedData, in LiveContainer or
# opened from quarantine.
flags="\"-ffile-prefix-map=$work=.\" -include sys/endian.h -DN_PATH_HOME=1024"
options=(
    -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF -DBUILD_TESTING=OFF
    -DUSE_KLATT=ON -DUSE_SPEECHPLAYER=ON -DUSE_MBROLA=OFF -DUSE_LIBPCAUDIO=OFF
    -DUSE_LIBSONIC=OFF -DSONIC_LIB=unused -DSONIC_INC=unused
    -DCMAKE_C_FLAGS="$flags" -DCMAKE_CXX_FLAGS="$flags"
)

build() { # <name> <target> <cmake options...>
    local dir="$work/build-$1" target=$2
    shift 2
    rm -rf "$dir"
    mkdir -p "$dir"
    if ! { cmake -S "$src" -B "$dir" "${options[@]}" "$@" &&
        cmake --build "$dir" --parallel "$jobs" --target "$target"; } >"$dir.log" 2>&1; then
        tail -30 "$dir.log" >&2
        echo "Building $dir failed. The whole log is in $dir.log." >&2
        return 1
    fi
}

# The dictionaries and phoneme tables are compiled by eSpeak-NG itself, running on this Mac.
build host data
data="$work/build-host/espeak-ng-data"
# CMake leaves out three languages whose voices it copies, and the extra words of Persian.
for language in fa fo kaa xex; do
    (
        cd "$work/build-host/dictsource"
        cp "$src/dictsource/${language}_"* .
        ESPEAK_DATA_PATH="$work/build-host" ../src/espeak-ng --compile="$language" >>"$work/build-host.log" 2>&1
    )
    [ -s "$data/${language}_dict" ] || { echo "No $language dictionary was compiled." >&2; exit 1; }
done

framework() { # <sdk> <clang target> <platform name> <plist key of the oldest system> <oldest system>
    local sdk=$1 triple=$2 platform=$3 minimum_key=$4 minimum=$5
    local dir="$work/build-$sdk" bundle="$work/build-$sdk/ESpeakNG.framework"
    local contents=$bundle resources=$bundle install=@rpath/ESpeakNG.framework/ESpeakNG
    if [ "$sdk" = macosx ]; then
        contents="$bundle/Versions/A" resources="$bundle/Versions/A/Resources"
        install=@rpath/ESpeakNG.framework/Versions/A/ESpeakNG
    fi
    mkdir -p "$contents/Headers" "$contents/Modules" "$resources/espeak-ng-data.bundle"

    xcrun --sdk "$sdk" clang++ -target "$triple" -dynamiclib -o "$contents/ESpeakNG" \
        -install_name "$install" -compatibility_version 1.0 -current_version "$ESPEAK_VERSION" \
        -Wl,-force_load,"$dir/src/libespeak-ng/libespeak-ng.a" \
        "$dir/src/ucd-tools/libucd.a" "$dir/src/speechPlayer/libspeechPlayer.a"
    strip -S -x "$contents/ESpeakNG"

    cp "$src/src/include/espeak-ng/speak_lib.h" "$contents/Headers/"
    sed 's|<espeak-ng/speak_lib.h>|<ESpeakNG/speak_lib.h>|' "$src/src/include/espeak-ng/espeak_ng.h" \
        >"$contents/Headers/espeak_ng.h"
    printf '#include <ESpeakNG/speak_lib.h>\n#include <ESpeakNG/espeak_ng.h>\n' >"$contents/Headers/ESpeakNG.h"
    printf 'framework module ESpeakNG {\n    umbrella header "ESpeakNG.h"\n\n    export *\n    module * { export * }\n}\n' \
        >"$contents/Modules/module.modulemap"
    cp -R "$data" "$resources/espeak-ng-data.bundle/"
    cp "$src/COPYING" "$src/COPYING.BSD2" "$src/COPYING.UCD" "$resources/"

    # The app finds the data by this identifier (ESpeakReferenceSynthesizer).
    plutil -create xml1 "$resources/Info.plist"
    local entry
    for entry in CFBundleIdentifier=com.kokoro.espeakng CFBundleName=ESpeakNG CFBundleExecutable=ESpeakNG \
        CFBundlePackageType=FMWK CFBundleInfoDictionaryVersion=6.0 CFBundleDevelopmentRegion=en \
        CFBundleShortVersionString="$ESPEAK_VERSION" CFBundleVersion="$ESPEAK_VERSION" "$minimum_key=$minimum"; do
        plutil -insert "${entry%%=*}" -string "${entry#*=}" "$resources/Info.plist"
    done
    plutil -insert CFBundleSupportedPlatforms -json "[\"$platform\"]" "$resources/Info.plist"

    if [ "$sdk" = macosx ]; then
        ln -s A "$bundle/Versions/Current"
        local name
        for name in ESpeakNG Headers Modules Resources; do ln -s "Versions/Current/$name" "$bundle/$name"; done
    fi
    codesign --force --sign - "$bundle" 2>/dev/null
}

ios=(-DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=$IOS_TARGET
    -DCMAKE_MACOSX_BUNDLE=OFF -DPTHREAD_LIB=pthread)
build iphoneos espeak-ng "${ios[@]}" -DCMAKE_OSX_SYSROOT=iphoneos
build iphonesimulator espeak-ng "${ios[@]}" -DCMAKE_OSX_SYSROOT=iphonesimulator
build macosx espeak-ng -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=$MACOS_TARGET
framework iphoneos "arm64-apple-ios$IOS_TARGET" iPhoneOS MinimumOSVersion "$IOS_TARGET"
framework iphonesimulator "arm64-apple-ios$IOS_TARGET-simulator" iPhoneSimulator MinimumOSVersion "$IOS_TARGET"
framework macosx "arm64-apple-macos$MACOS_TARGET" MacOSX LSMinimumSystemVersion "$MACOS_TARGET"

rm -rf "$out"
xcodebuild -create-xcframework -output "$out" \
    -framework "$work/build-iphoneos/ESpeakNG.framework" \
    -framework "$work/build-iphonesimulator/ESpeakNG.framework" \
    -framework "$work/build-macosx/ESpeakNG.framework" >/dev/null
# xcodebuild lists the platforms in a random order.
python3 -I - "$out/Info.plist" <<'PYTHON'
import plistlib
import sys

with open(sys.argv[1], "rb") as file:
    info = plistlib.load(file)
info["AvailableLibraries"].sort(key=lambda library: library["LibraryIdentifier"])
with open(sys.argv[1], "wb") as file:
    plistlib.dump(info, file)
PYTHON

# Fixed dates and order keep the archives the same too.
export TZ=UTC
find "$out" -exec touch -h -t 202501200000 {} +
(cd "$work" && find ESpeakNG.xcframework | LC_ALL=C sort | zip -q -X -y - -@) >"$out.zip"
if [ "$work" != "$here" ]; then
    pack="$work/ESpeakNG-source"
    rm -rf "$pack"
    mkdir -p "$pack/source"
    git -C "$src" archive "$ESPEAK_COMMIT" | tar -x -C "$pack/source"
    cp "$here/build.sh" "$pack/"
    sed -e "s/@COMMIT@/$ESPEAK_COMMIT/" -e "s/@DESCRIPTION@/$ESPEAK_DESCRIPTION/" \
        -e "s/@XCODE@/$(xcodebuild -version | paste -s -d ' ' -)/" "$here/SOURCE.md" >"$pack/README.md"
    find "$pack" -exec touch -h -t 202501200000 {} +
    (cd "$work" && find ESpeakNG-source ! -type d | LC_ALL=C sort |
        tar -c --format ustar --uid 0 --gid 0 --uname '' --gname '' -T -) | gzip -n >"$pack.tar.gz"
fi

echo "eSpeak-NG $ESPEAK_VERSION (${ESPEAK_COMMIT:0:8}): $out"
echo "Checksum of $out.zip: $(swift package compute-checksum "$out.zip")"
