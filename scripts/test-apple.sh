#!/bin/sh
# Tests the app with the core that scripts/apple-core.sh built last.
#
#     scripts/test-apple.sh macos             the tests without an interface
#     scripts/test-apple.sh ios               the same in a simulator, and those of the reader of the iPhone
#     scripts/test-apple.sh compile           only builds the app and its interface tests for the simulator
#     scripts/test-apple.sh simulator BOOK    imports the EPUB, reads, closes and opens it again, and writes an
#                                             entry. The pictures are in .tmp/shots. ONLY=name runs one test.
#                                             MODELS=FOLDER, with the model `phonon` in it, also lets it speak.
#                                             RECORDING=NAME of an audio file that is in Files on the simulator, without what follows its last dot,
#                                             and TEXT=FILE with what it says also have it aligned, with `aligner` in MODELS.
#                                             DOWNLOADS=FOLDER, which is emptied, also downloads the voices
set -e
action=test
cd "$(dirname "$0")/.."
(cd apple && xcodegen generate --quiet)
if [ "$1" = simulator ]; then
    export TEST_RUNNER_KORO_BOOK=$(cd "$(dirname "$2")" && pwd)/$(basename "$2") TEST_RUNNER_KORO_SHOTS=$PWD/.tmp/shots
    export TEST_RUNNER_KORO_MODELS=${MODELS:+$(cd "$MODELS" && pwd)}
    export TEST_RUNNER_KORO_RECORDING=$RECORDING TEST_RUNNER_KORO_TEXT=${TEXT:+$(cd "$(dirname "$TEXT")" && pwd)/$(basename "$TEXT")}
    if [ -n "$DOWNLOADS" ]; then
        rm -rf "$DOWNLOADS/phonon" "$DOWNLOADS/.loading"
        mkdir -p "$DOWNLOADS"
        export TEST_RUNNER_KORO_DOWNLOADS=$(cd "$DOWNLOADS" && pwd)
    fi
    mkdir -p .tmp/shots
    device=${DEVICE:-$(xcrun simctl list devices available | sed -nE 's/^ *iPhone.*\(([0-9A-F-]{36})\).*/\1/p' | head -1)}
    set -- -scheme KoroUITests -destination "id=$device" ${ONLY:+-only-testing:KoroUITests/ReadingTests/$ONLY}
elif [ "$1" = ios ]; then
    device=${DEVICE:-$(xcrun simctl list devices available | sed -nE 's/^ *iPhone.*\(([0-9A-F-]{36})\).*/\1/p' | head -1)}
    set -- -scheme Koro -destination "id=$device"
elif [ "$1" = compile ]; then
    action=build-for-testing
    set -- -scheme KoroUITests -destination 'generic/platform=iOS Simulator'
else
    set -- -scheme Koro -destination 'platform=macOS' CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=-
fi
xcodebuild -project apple/Koro.xcodeproj -derivedDataPath target/xcode "$@" -quiet $action
