#!/bin/sh
# Builds the core and the test app for iPhone: TEAM=... scripts/build-apple.sh
set -e
cd "$(dirname "$0")/.."
out=apple/generated
IPHONEOS_DEPLOYMENT_TARGET=27.0 cargo build --release -p koro-ffi --target aarch64-apple-ios --target-dir target/ios
library=target/ios/aarch64-apple-ios/release/libkoro.a
rm -rf $out && mkdir -p $out/headers
cargo run -q -p koro-ffi --features bindgen --bin uniffi-bindgen -- \
    generate --library $library --language swift --no-format --out-dir $out
mv $out/koroFFI.h $out/headers/
mv $out/koroFFI.modulemap $out/headers/module.modulemap
xcodebuild -create-xcframework -library $library -headers $out/headers -output $out/KoroCore.xcframework >/dev/null
(cd apple && xcodegen generate --quiet)
xcodebuild -project apple/Koro.xcodeproj -scheme Probe -configuration Release -destination generic/platform=iOS \
    -derivedDataPath target/xcode DEVELOPMENT_TEAM="${TEAM:?}" -allowProvisioningUpdates -quiet build
