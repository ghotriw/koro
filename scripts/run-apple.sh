#!/bin/sh
# Installs the test app, copies its files and runs it: scripts/run-apple.sh DEVICE
# The files are in .tmp/probe-apple: phonon (Core ML), conformer.mlmodelc, chapter.txt, short.mp3, short.txt.
set -e
cd "$(dirname "$0")/.."
app=io.github.ghotriw.koro.probe
xcrun devicectl device install app --quiet --device "$1" target/xcode/Build/Products/Release-iphoneos/Probe.app
[ "$2" = keep ] || xcrun devicectl device copy to --quiet --device "$1" --domain-type appDataContainer --domain-identifier $app \
    --source .tmp/probe-apple/ --destination Documents/
xcrun devicectl device process launch --device "$1" --terminate-existing --console $app
