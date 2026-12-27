#!/bin/sh
# Tests the app with the core that scripts/build-android.sh built last.
#
#     scripts/test-android.sh             the tests that need no device; those for the emulator are only compiled
#     scripts/test-android.sh emulator    the reader with the core, in the emulator that runs. Never on a phone
set -e
cd "$(dirname "$0")/../android"
export JAVA_HOME=${JAVA_HOME:-/opt/homebrew/opt/openjdk} ANDROID_HOME=${ANDROID_HOME:-$HOME/Library/Android/sdk}
if [ "$1" = emulator ]; then
    ANDROID_SERIAL=$(adb devices | sed -n 's/^\(emulator-[0-9]*\).*/\1/p' | head -1)
    [ -n "$ANDROID_SERIAL" ] || { echo "No emulator runs" >&2; exit 1; }
    export ANDROID_SERIAL
    ./gradlew --quiet :app:connectedDebugAndroidTest
else
    ./gradlew --quiet :app:testDebugUnitTest :app:compileDebugAndroidTestKotlin
fi
