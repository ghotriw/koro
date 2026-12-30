#!/bin/sh
# Builds the core for Apple systems with its Swift bindings: scripts/apple-core.sh [macos] [ios] [simulator]
# Without a system it builds for all of them. The result is in apple/generated.
set -eu
for system; do
    case $system in
        macos|ios|simulator) ;;
        *) echo "Unknown system: $system" >&2; exit 2 ;;
    esac
done
cd "$(dirname "$0")/.."
out=apple/generated
[ $# -gt 0 ] || set -- macos ios simulator
export MACOSX_DEPLOYMENT_TARGET=27.0 IPHONEOS_DEPLOYMENT_TARGET=27.0
rm -rf $out && mkdir -p $out/headers $out/swift
libraries=
for system; do
    case $system in
        macos) target=aarch64-apple-darwin ;;
        ios) target=aarch64-apple-ios ;;
        simulator) target=aarch64-apple-ios-sim ;;
    esac
    cargo build --release -p koro-ffi --target $target
    library=target/$target/release/libkoro.a
    libraries="$libraries -library $library"
done
cargo run --quiet -p koro-ffi --features bindgen --bin uniffi-bindgen -- \
    generate --library $library --language swift --no-format --out-dir $out
# The headers are not in the framework: Xcode would copy them, and the module would be there twice.
mv $out/koro.swift $out/swift/
mv $out/koroFFI.h $out/headers/
mv $out/koroFFI.modulemap $out/headers/module.modulemap
xcodebuild -create-xcframework $libraries -output $out/KoroCore.xcframework >/dev/null
