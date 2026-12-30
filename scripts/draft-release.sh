#!/bin/bash
# The Apple artifacts contain a directory each. The signing job uploads flat files.
set -euo pipefail
tag=$1
packages=$2
[[ $tag =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-beta\.[0-9]+)?$ ]] || exit 2
[[ $(git rev-parse "refs/tags/$tag^{commit}") == "$(git rev-parse HEAD)" ]] || exit 1
name=Koro-${tag#v}
assets=()
for file in "$packages/$name-macos/$name-macos.zip" "$packages/$name-ios/$name-ios.ipa" "$packages/$name-android.apk"; do
    [[ -s $file && -f $file.sha256 ]] || { echo "Missing package or checksum: $file" >&2; exit 1; }
    [[ $(cd "$(dirname "$file")" && shasum -a 256 "$(basename "$file")") == "$(cat "$file.sha256")" ]] ||
        { echo "Checksum mismatch: $file" >&2; exit 1; }
    assets+=("$file" "$file.sha256")
done

releases=$(gh api --paginate 'repos/{owner}/{repo}/releases?per_page=100' --jq '.[].tag_name')
if grep -Fxq "$tag" <<<"$releases"; then
    echo "A release or draft already exists for $tag. Review it before retrying." >&2
    exit 1
fi
flags=(--draft --verify-tag --title "Koro ${tag#v}" --notes-file -)
if [[ $tag == *-beta.* ]]; then flags+=(--prerelease); fi
notes=$(python3 "$(dirname "$0")/release-notes.py" "$tag")
gh release create "$tag" "${flags[@]}" "${assets[@]}" <<<"$notes"
