#!/bin/sh
# Tests the app with the core that scripts/apple-core.sh built last.
#
#     scripts/test-apple.sh macos             the tests without an interface
#     scripts/test-apple.sh simulator BOOK    imports the EPUB, reads, closes and opens it again, and writes an
#                                             entry. The pictures are in .tmp/shots. ONLY=name runs one test
set -e
cd "$(dirname "$0")/.."
(cd apple && xcodegen generate --quiet)
if [ "$1" = simulator ]; then
    export TEST_RUNNER_KORO_BOOK=$(cd "$(dirname "$2")" && pwd)/$(basename "$2") TEST_RUNNER_KORO_SHOTS=$PWD/.tmp/shots
    mkdir -p .tmp/shots
    device=${DEVICE:-$(xcrun simctl list devices available | sed -nE 's/^ *iPhone.*\(([0-9A-F-]{36})\).*/\1/p' | head -1)}
    set -- -scheme KoroUITests -destination "id=$device" ${ONLY:+-only-testing:KoroUITests/ReadingTests/$ONLY}
else
    set -- -scheme Koro -destination 'platform=macOS' CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=-
fi
xcodebuild -project apple/Koro.xcodeproj -derivedDataPath target/xcode "$@" -quiet test
