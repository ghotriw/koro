#!/bin/sh
# Builds the core and the app.
set -eu
[ "$#" -eq 0 ] || { echo "Usage: $0" >&2; exit 2; }
cd "$(dirname "$0")/.."
scripts/android-core.sh
scripts/android-app.sh
