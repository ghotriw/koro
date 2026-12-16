#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

usage() {
    echo "Usage: ./models.sh {prepare|build|verify|publish} {kokoro|phonon}"
    echo "       ./models.sh verify {kokoro|phonon} <HF commit>"
}

case ${1:-} in
    -h|--help) usage; exit 0 ;;
    prepare|build|publish) [[ $# == 2 ]] || { usage >&2; exit 2; } ;;
    verify) [[ $# == 2 || ( $# == 3 && $3 =~ ^[0-9a-f]{40}$ ) ]] || { usage >&2; exit 2; } ;;
    *) usage >&2; exit 2 ;;
esac

tools=Tools/ModelPublishing
id=$2
case "$id" in
    kokoro)
        scripts="$tools/Kokoro"
        repo=ghotriw/koro-kokoro-coreml
        ;;
    phonon)
        scripts="$tools/Phonon"
        repo=ghotriw/koro-phonon-40m-en-coreml
        ;;
    *) usage >&2; exit 2 ;;
esac
pack=".tmp/packs/$id"

verify_pack() {
    [[ -d "$pack" ]] || { echo "Run ./models.sh build $id first." >&2; exit 1; }
    case "$id" in
        kokoro) KORO_KOKORO_PACK="$PWD/$pack" swift test --package-path Packages/KoroKokoro ;;
        phonon) python3 -I "$scripts/check_bundle.py" "$pack" --exact ;;
    esac
}

case "$1" in
    prepare) bash "$scripts/prepare.sh" ;;
    build) bash "$scripts/assemble.sh" ;;
    verify)
        verify_pack
        if [[ $# == 3 ]]; then
            bash "$tools/publish_model.sh" "$id" "$pack" "$repo" --verify-only "$3"
        fi
        ;;
    publish)
        bash "$scripts/assemble.sh"
        verify_pack
        bash "$tools/publish_model.sh" "$id" "$pack" "$repo"
        ;;
esac
