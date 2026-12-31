#!/bin/sh
# Checks everything that needs no device: scripts/check.sh [core] [apple] [android]
# Without a part it checks all of them. Stops at the first failure.
#
#     core       format, clippy and the tests of the crates
#     apple      builds the core and its bindings, tests the app on the Mac, builds it and its
#                interface tests for the simulator
#     apple-app  the same Apple checks with the core and bindings already built for all systems
#     android    builds the core, its bindings and the Debug app, and runs the tests that need no device
#     android-app  the same Android checks with the core and bindings already built
set -eu
cd "$(dirname "$0")/.."
[ $# -gt 0 ] || set -- core apple android
for part; do
    case $part in core | apple | apple-app | android | android-app) ;; *) echo "Unknown part: $part" >&2; exit 2 ;; esac
done

step() {
    echo "== $*"
    "$@"
}

for part; do
    case $part in
        core)
            step cargo fmt --all --check
            step cargo clippy --quiet --workspace --all-targets -- -D warnings
            step cargo test --quiet --workspace
            ;;
        apple | apple-app)
            # For every system: a build for one of them deletes the others from apple/generated.
            if [ "$part" = apple ]; then step scripts/apple-core.sh; fi
            step scripts/test-apple.sh macos
            # The tests on the Mac do not compile what is for iOS only.
            step scripts/test-apple.sh compile
            ;;
        android | android-app)
            if [ "$part" = android ]; then step scripts/android-core.sh; fi
            step scripts/test-android.sh
            ;;
    esac
done
echo "== All passed: $*"
