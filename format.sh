#!/usr/bin/env bash
# Formats or lints the Swift sources with the swift-format bundled with Xcode, configured by .swift-format.
#   ./format.sh        format in place
#   ./format.sh lint   report style violations and fail on any
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")"

SWIFT_FORMAT_BIN="$(xcrun --find swift-format 2>/dev/null || command -v swift-format 2>/dev/null || true)"
if [[ -z "$SWIFT_FORMAT_BIN" ]]; then
    echo "Error: swift-format not found. Install Xcode or run 'brew install swift-format'." >&2
    exit 1
fi

# App, app tests and local packages. Dependencies/ holds submodule checkouts, which stay as upstream wrote them.
TARGETS=(Koro KoroTests)
for dir in Packages/*/Sources Packages/*/Tests test/*/Tests; do
    [[ -d "$dir" ]] && TARGETS+=("$dir")
done

case "${1:-format}" in
    format)
        "$SWIFT_FORMAT_BIN" format --in-place --recursive --parallel "${TARGETS[@]}"
        ;;
    lint)
        "$SWIFT_FORMAT_BIN" lint --recursive --parallel --strict "${TARGETS[@]}"
        ;;
    *)
        echo "Usage: $0 [format|lint]" >&2
        exit 1
        ;;
esac
