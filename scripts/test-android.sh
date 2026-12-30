#!/bin/sh
# Tests the app with the core that scripts/android-core.sh built last.
#
#     scripts/test-android.sh             JVM tests, Debug APK and compilation of device tests
#     scripts/test-android.sh emulator    the reader with the core, in a running emulator (DEVICE=id). Never on a phone
#
# MODELS=FOLDER, with Phonon in FOLDER/phonon, also tests that a text is spoken. ONLY=koro.ReaderTest runs one class.
# DOWNLOADS=1 also downloads the voices from where they are published, 81 MB.
set -eu
case "$#:${1:-}" in
    0:) ;;
    1:emulator)
        case ${DEVICE:-} in
            ''|emulator-?*) ;;
            *) echo "DEVICE must name an emulator" >&2; exit 2 ;;
        esac ;;
    *) echo "Usage: $0 [emulator]" >&2; exit 2 ;;
esac
if [ -n "${MODELS:-}" ]; then MODELS=$(cd "$MODELS" && pwd); fi
cd "$(dirname "$0")/.."
. scripts/android-env.sh
cd android
if [ "${1:-}" = emulator ]; then
    ANDROID_SERIAL=${DEVICE:-$(adb devices | sed -n 's/^\(emulator-[0-9]*\).*/\1/p' | head -1)}
    models=
    downloads=
    if [ "${DOWNLOADS:-}" = 1 ]; then downloads=1; fi
    [ -n "$ANDROID_SERIAL" ] || { echo "No emulator runs" >&2; exit 1; }
    export ANDROID_SERIAL
    if [ -n "${MODELS:-}" ]; then
        # Where an app can read what adb has put there.
        models=/data/local/tmp/koro-models
        # Nothing stays there from another run.
        adb shell "rm -rf $models && mkdir -p $models"
        adb push "$MODELS/." $models/ >/dev/null
        adb shell chmod -R a+rX $models
    fi
    argument=-Pandroid.testInstrumentationRunnerArguments
    ./gradlew --quiet :app:connectedDebugAndroidTest ${ONLY:+$argument.class=$ONLY} ${models:+$argument.models=$models} \
        ${downloads:+$argument.downloads=1}
    # Gradle calls it a success when the app could not be installed and nothing ran.
    grep -q '<testcase' app/build/outputs/androidTest-results/connected/debug/*.xml || { echo "No test ran" >&2; exit 1; }
else
    ./gradlew --quiet :app:assembleDebug :app:testDebugUnitTest :app:compileDebugAndroidTestKotlin
fi
