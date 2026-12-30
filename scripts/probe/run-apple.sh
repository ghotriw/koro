#!/bin/sh
# Runs Probe: DEVICE=id scripts/probe/run-apple.sh [keep]
# keep skips both installation and file transfer.
# The files are in .tmp/probe-apple: phonon (Core ML), conformer.mlmodelc, chapter.txt, short.mp3, short.txt.
set -eu
case "$#:${1:-}" in
    0:|1:keep) ;;
    *) echo "Usage: DEVICE=id $0 [keep]" >&2; exit 2 ;;
esac
[ -n "${DEVICE:-}" ] || { echo "Set DEVICE to the phone ID" >&2; exit 2; }
cd "$(dirname "$0")/../.."
app=io.github.ghotriw.koro.probe
if [ "${1:-}" != keep ]; then
    xcrun devicectl device install app --quiet --device "$DEVICE" target/xcode/Build/Products/Release-iphoneos/Probe.app
    xcrun devicectl device copy to --quiet --device "$DEVICE" --domain-type appDataContainer --domain-identifier $app \
        --source .tmp/probe-apple/ --destination Documents/
fi
xcrun devicectl device process launch --device "$DEVICE" --terminate-existing --console $app
