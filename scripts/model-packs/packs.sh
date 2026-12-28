#!/bin/bash
# The models that the apps download from Hugging Face. See README.md beside this file.
set -euo pipefail
cd "$(dirname "$0")/../.."
exec python3 -I scripts/model-packs/packs.py "$@"
