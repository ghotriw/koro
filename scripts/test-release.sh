#!/bin/bash
# Exercise the release scripts with local tags, stub packages and no GitHub access.
set -euo pipefail
[ "$#" -eq 0 ] || { echo "Usage: $0" >&2; exit 2; }
scripts=$(cd "$(dirname "$0")" && pwd)
temp=$(mktemp -d)
trap 'rm -rf "$temp"' EXIT
cd "$temp"
git init -q
git config user.name Test
git config user.email test@example.org
commit() { git -c commit.gpgsign=false commit -q --allow-empty "$@"; }
commit -m "Initial import"
git tag v0.1.0-beta.1
python3 "$scripts/release-notes.py" > first
grep -q 'Initial import' first
commit -m "feat(reader): add a menu"
commit -m "fix: restore the reading position"
commit -m "refactor!: change the API"
commit -m "Legacy subject"
git tag v0.1.0-beta.2
git tag v0.1.0
git tag unrelated
cat > gh <<'STUB'
#!/bin/bash
case "$1 $2" in
    'api --paginate') echo "${EXISTING:-}" ;;
    'release create') printf '%s\n' "$@" > args; cat > notes ;;
    *) exit 1 ;;
esac
STUB
chmod +x gh
export PATH="$PWD:$PATH"
draft() { "$scripts/draft-release.sh" "$1" packages; }
for version in 0.1.0-beta.2 0.1.0; do
    name=Koro-$version
    mkdir -p "packages/$name-macos" "packages/$name-ios"
    for file in "$name-macos/$name-macos.zip" "$name-ios/$name-ios.ipa" "$name-android.apk"; do
        (cd "packages/$(dirname "$file")"; asset=$(basename "$file"); echo test > "$asset"; shasum -a 256 "$asset" > "$asset.sha256")
    done
    touch "packages/$name-android.so" "packages/$name-android-unsigned.apk"
    draft "v$version"
    grep -qx -- '--draft' args
    [[ $(grep -c '^packages/' args) == 6 ]]
    [[ $(grep -c '\.sha256$' args) == 3 ]]
    if [[ $version == 0.1.0-beta.2 ]]; then
        grep -qx -- '--prerelease' args
        grep -q 'Changes since v0.1.0-beta.1' notes
        for title in 'Breaking changes' Features Fixes 'Other changes'; do grep -qx "## $title" notes; done
        grep -Fq '**reader**: add a menu' notes
        grep -q 'Legacy subject' notes
        if grep -q 'Initial import' notes; then exit 1; fi
    else
        if grep -qx -- '--prerelease' args; then exit 1; fi
        grep -Fxq 'Changes since v0.1.0-beta.2' notes
        grep -Fxq 'No new changes.' notes
    fi
    mv args previous-args
    if EXISTING="v$version" draft "v$version" 2>error; then exit 1; fi
    grep -q 'already exists' error
    echo modified >> "packages/$name-android.apk"
    if draft "v$version" 2>error; then exit 1; fi
    grep -q 'Checksum mismatch' error
    [[ ! -e args ]]
done
git tag v0.1.0-beta.10
python3 "$scripts/release-notes.py" v0.1.0 > notes
grep -Fxq 'Changes since v0.1.0-beta.10' notes
commit -m "docs: update the guide"
python3 "$scripts/release-notes.py" v0.1.1 > notes
grep -Fxq 'Changes since v0.1.0' notes
grep -q 'update the guide' notes
echo "Release tests passed"
