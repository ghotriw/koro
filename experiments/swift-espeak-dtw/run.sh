#!/usr/bin/env bash
set -euo pipefail
SCRIPT_DIR="$(cd -- "$(dirname -- "$0")" && pwd)"
BUILD_DIR="$(mktemp -d)"
trap 'rm -rf "$BUILD_DIR"' EXIT
ESPEAK_PREFIX="$(brew --prefix espeak)"
cc -O2 -I"$ESPEAK_PREFIX/share/doc/espeak" "$SCRIPT_DIR/espeak_bridge.c" \
  -L"$ESPEAK_PREFIX/lib" -lespeak -Wl,-rpath,"$ESPEAK_PREFIX/lib" \
  -o "$BUILD_DIR/.espeak_bridge"
swift build --package-path "$SCRIPT_DIR/SpeechAlignment" -c release
BIN_PATH="$(swift build --package-path "$SCRIPT_DIR/SpeechAlignment" -c release --show-bin-path)"
CLI_BIN="$BIN_PATH/AlignmentCLI"
ESPEAK_BRIDGE_PATH="$BUILD_DIR/.espeak_bridge" \
  exec "$CLI_BIN" "$@"
