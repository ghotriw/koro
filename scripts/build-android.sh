#!/bin/sh
# Builds the core and an app for Android: scripts/build-android.sh [app|probe]
set -e
cd "$(dirname "$0")/.."
. scripts/android-env.sh
app=${1:-app}
out=android/generated
cargo build --release -p koro-ffi --target aarch64-linux-android --target-dir target/android
library=target/android/aarch64-linux-android/release/libkoro.so
mkdir -p $out/jniLibs/arm64-v8a
"$tools/bin/llvm-strip" -o $out/jniLibs/arm64-v8a/libkoro.so $library
# Rust's own C++ library is linked in; the one of ONNX Runtime is not.
cp "$tools/sysroot/usr/lib/aarch64-linux-android/libc++_shared.so" $out/jniLibs/arm64-v8a/
rm -rf $out/kotlin
cargo run -q -p koro-ffi --features bindgen --bin uniffi-bindgen -- \
    generate --library $library --language kotlin --no-format --out-dir $out/kotlin
export JAVA_HOME=${JAVA_HOME:-/opt/homebrew/opt/openjdk} ANDROID_HOME=${ANDROID_HOME:-$HOME/Library/Android/sdk}
(cd android && ./gradlew --quiet ":$app:assembleRelease")
ls -l "android/$app/build/outputs/apk/release/$app-release.apk"
