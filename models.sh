#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

source Tools/Shell/log.sh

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
        model=Kokoro
        repo=ghotriw/koro-kokoro-coreml
        ;;
    phonon)
        model=Phonon
        repo=ghotriw/koro-phonon-40m-en-coreml
        ;;
    *) usage >&2; exit 2 ;;
esac
scripts="$tools/$model"
pack=".tmp/packs/$id"

verify_pack() {
    [[ -d "$pack" ]] || { echo "Run ./models.sh build $id first." >&2; return 1; }
    case "$id" in
        kokoro) KORO_KOKORO_PACK="$PWD/$pack" swift test --package-path Packages/KoroKokoro ;;
        phonon) python3 -I "$scripts/check_bundle.py" "$pack" --exact ;;
    esac
}

case "$1" in
    prepare) action=Prepare ;;
    build) action=Build ;;
    verify) action=Verify ;;
    publish) action=Publish ;;
esac
log_header "$model" "$action"

case "$1" in
    prepare) log_step live "Preparing $model" bash "$scripts/prepare.sh" ;;
    build) log_step spin "Assembling model pack" bash "$scripts/assemble.sh" ;;
    verify)
        log_step spin "Verifying model pack" verify_pack
        if [[ $# == 3 ]]; then
            log_step spin "Checking Hugging Face revision" bash "$tools/publish_model.sh" "$id" "$pack" "$repo" --verify-only "$3"
        fi
        ;;
    publish)
        log_step spin "Assembling model pack" bash "$scripts/assemble.sh"
        log_step spin "Verifying model pack" verify_pack
        log_step live "Publishing to Hugging Face" bash "$tools/publish_model.sh" "$id" "$pack" "$repo"
        ;;
esac
