# Source this for Gradle and the arm64 Android toolchain.
export JAVA_HOME=${JAVA_HOME:-/opt/homebrew/opt/openjdk}
export ANDROID_HOME=${ANDROID_HOME:-$HOME/Library/Android/sdk}
# KORO_ARM64_FEATURES chooses the instructions; empty runs on every phone, the Redmi 10C included.
NDK=${ANDROID_NDK_HOME:-/opt/homebrew/share/android-ndk}
case $(uname -s) in
    Darwin) host=darwin-x86_64 ;;
    Linux) host=linux-x86_64 ;;
    *) echo "Unsupported NDK host" >&2; exit 1 ;;
esac
ndk_tools=$NDK/toolchains/llvm/prebuilt/$host
features=${KORO_ARM64_FEATURES:-}
export CC_aarch64_linux_android="$ndk_tools/bin/aarch64-linux-android33-clang"
export CXX_aarch64_linux_android="$ndk_tools/bin/aarch64-linux-android33-clang++"
export AR_aarch64_linux_android="$ndk_tools/bin/llvm-ar"
export CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER="$CC_aarch64_linux_android"
# Pages of 16 KB, which Android 15 and later may have.
export CARGO_TARGET_AARCH64_LINUX_ANDROID_RUSTFLAGS="-C target-cpu=generic${features:+ -C target-feature=$features} -C link-arg=-Wl,--build-id -C link-arg=-Wl,-z,max-page-size=16384"
