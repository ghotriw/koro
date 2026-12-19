#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p outputs
src=../../Packages/SpeechAlignment/Sources
sed '/^import AudioProcessing$/d; /^import SpeechAlignmentCore$/d' "$src/SpeechAlignmentRuntime/AudioPreparation.swift" > outputs/Preparation.swift
swiftc -O -swift-version 5 -module-cache-path "$(cd ../.. && pwd)/.tmp/swift-modulecache" -suppress-warnings \
    "$src/AudioProcessing/AudioConverter.swift" "$src"/SpeechAlignmentCore/*.swift \
    outputs/Preparation.swift Bench.swift -o outputs/bench
if [[ ${1:-} == --build-only ]]; then exit 0; fi
outputs/bench ../../.tmp/audio_tmp/*.mp3
python3 profiles.py
