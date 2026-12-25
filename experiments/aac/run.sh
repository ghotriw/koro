#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p outputs
src=../../Packages/KoroAlignment/Sources
swift package --package-path ../../Packages/KoroAlignment resolve
core=../../Packages/KoroAlignment/.build/checkouts/swift-forced-alignment/Sources/ForcedAlignment
sed '/^import AudioProcessing$/d; /^import ForcedAlignment$/d' \
    "$src"/KoroAlignment/{AudioPreparation,AlignmentTranscript,BookAlignmentError}.swift > outputs/Preparation.swift
swiftc -O -swift-version 5 -module-cache-path "$(cd ../.. && pwd)/.tmp/swift-modulecache" -suppress-warnings \
    "$src"/AudioProcessing/*.swift "$core"/*.swift \
    outputs/Preparation.swift Bench.swift -o outputs/bench
if [[ ${1:-} == --build-only ]]; then exit 0; fi
outputs/bench ../../.tmp/audio_tmp/*.mp3
python3 profiles.py
