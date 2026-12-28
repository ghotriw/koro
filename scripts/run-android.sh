#!/bin/sh
# Installs the probe, copies its files and runs it: scripts/run-android.sh [keep]
# `keep` runs the app that is installed. The screen has to be on. Xiaomi's phones ask on the screen before they install, for a few seconds.
# The files are in .tmp: models/phonon-40m-en, conformer.onnx, chapter.txt, chapter.mp3, short.mp3, short.txt.
set -e
cd "$(dirname "$0")/.."
app=io.github.ghotriw.koro.probe
files=/sdcard/Android/data/$app/files
[ "$1" = keep ] || adb install -r android/probe/build/outputs/apk/release/probe-release.apk >/dev/null
adb shell mkdir -p $files/phonon
adb push --sync .tmp/models/phonon-40m-en/. $files/phonon/ >/dev/null
adb push --sync .tmp/conformer.onnx .tmp/chapter.txt .tmp/chapter.mp3 .tmp/short.mp3 .tmp/short.txt $files/ >/dev/null
# What adb makes belongs to it, and on Android 15 an app cannot look into it.
adb shell chmod -R a+rX $files/phonon
adb logcat -c
adb shell am start -S -n $app/koro.probe.MainActivity >/dev/null
# Ends with the test, or after eight minutes.
adb logcat -s KoroProbe:I AndroidRuntime:E -v raw & log=$!
for _ in $(seq 240); do
    sleep 2
    adb logcat -d -s KoroProbe:I AndroidRuntime:E -v raw | grep -qE '^(DONE|FAILED|FATAL)' && break
done
sleep 1
kill $log
