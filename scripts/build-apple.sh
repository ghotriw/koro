#!/bin/sh
# Builds the core for all systems and the app for [macos|ios|simulator].
set -eu
[ "$#" -gt 0 ] || set -- macos
case "$#:$1" in
    1:macos|1:ios|1:simulator) ;;
    *) echo "Usage: $0 [macos|ios|simulator]" >&2; exit 2 ;;
esac
cd "$(dirname "$0")/.."
scripts/apple-core.sh
scripts/apple-app.sh "$1"
