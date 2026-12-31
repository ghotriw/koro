#!/bin/sh
# Tests the app with the core that scripts/apple-core.sh built last.
#
#     scripts/test-apple.sh macos             the tests without an interface (default)
#     scripts/test-apple.sh ios               the same in a simulator, and those of the reader of the iPhone
#     scripts/test-apple.sh compile           only builds the app and its interface tests for the simulator
#     scripts/test-apple.sh simulator [BOOK.epub]  imports Long.epub or the given book, reads, closes and opens it again, and writes an
#                                             entry. The pictures are in .tmp/shots. DEVICE=id selects a simulator, ONLY=name runs one test.
#                                             MODELS=FOLDER, with the model `phonon` in it, also lets it speak.
#                                             RECORDING=NAME of an audio file that is in Files on the simulator, without what follows its last dot,
#                                             and TEXT=FILE with what it says also have it aligned, with `aligner` in MODELS.
#                                             DOWNLOADS=1 also downloads the voices
set -eu
case "$#:${1:-}" in
    0:) set -- macos ;;
    1:macos|1:ios|1:compile|1:simulator) ;;
    2:simulator)
        [ -f "$2" ] || { echo "Book not found: $2" >&2; exit 2; }
        export TEST_RUNNER_KORO_BOOK=$(cd "$(dirname "$2")" && pwd)/$(basename "$2")
        ;;
    *) echo "Usage: $0 [macos|ios|compile|simulator [BOOK.epub]]" >&2; exit 2 ;;
esac
action=test
cd "$(dirname "$0")/.."
(cd apple && xcodegen generate --quiet)
if [ "$1" = simulator ] || [ "$1" = ios ]; then
    device=${DEVICE:-$(xcrun simctl list devices available | sed -nE 's/^ *iPhone.*\(([0-9A-F-]{36})\).*/\1/p' | head -1)}
fi
if [ "$1" = simulator ]; then
    export TEST_RUNNER_KORO_SHOTS=$PWD/.tmp/shots
    export TEST_RUNNER_KORO_MODELS=${MODELS:+$(cd "$MODELS" && pwd)}
    export TEST_RUNNER_KORO_RECORDING=${RECORDING:-} TEST_RUNNER_KORO_TEXT=${TEXT:+$(cd "$(dirname "$TEXT")" && pwd)/$(basename "$TEXT")}
    if [ "${DOWNLOADS:-}" = 1 ]; then
        rm -rf .tmp/downloads/phonon .tmp/downloads/.loading
        mkdir -p .tmp/downloads
        export TEST_RUNNER_KORO_DOWNLOADS=$PWD/.tmp/downloads
    fi
    mkdir -p .tmp/shots
    set -- -scheme KoroUITests -destination "platform=iOS Simulator,id=$device" ${ONLY:+-only-testing:KoroUITests/ReadingTests/$ONLY}
elif [ "$1" = ios ]; then
    set -- -scheme Koro -destination "platform=iOS Simulator,id=$device"
elif [ "$1" = compile ]; then
    action=build-for-testing
    set -- -scheme KoroUITests -destination 'generic/platform=iOS Simulator'
else
    set -- -scheme Koro -destination 'platform=macOS' CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=-
fi
# -quiet hides the assertion and the arguments of a failing test in the CI log.
if [ -z "${CI:-}" ] || [ "$action" != test ]; then set -- "$@" -quiet; fi
xcodebuild -project apple/Koro.xcodeproj -derivedDataPath target/xcode "$@" $action
