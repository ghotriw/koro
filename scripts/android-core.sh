#!/bin/sh
# Builds the Android core and Kotlin bindings into android/generated.
set -eu
[ "$#" -eq 0 ] || { echo "Usage: $0" >&2; exit 2; }
cd "$(dirname "$0")/.."
. scripts/android-env.sh
out=android/generated
cargo build --release -p koro-ffi --target aarch64-linux-android
library=target/aarch64-linux-android/release/libkoro.so
mkdir -p $out/jniLibs/arm64-v8a
"$ndk_tools/bin/llvm-strip" -o $out/jniLibs/arm64-v8a/libkoro.so $library
# Rust's own C++ library is linked in; the one of ONNX Runtime is not.
"$ndk_tools/bin/llvm-strip" -o "$out/jniLibs/arm64-v8a/libc++_shared.so" \
    "$ndk_tools/sysroot/usr/lib/aarch64-linux-android/libc++_shared.so"
rm -rf $out/kotlin
cargo run -q -p koro-ffi --features bindgen --bin uniffi-bindgen -- \
    generate --library $library --language kotlin --no-format --out-dir $out/kotlin
