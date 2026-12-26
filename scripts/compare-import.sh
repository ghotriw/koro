#!/bin/sh
# Imports EPUB files with koro-swift and with this core and shows where they differ.
#
#     scripts/compare-import.sh FOLDER
#
# The results stay in .tmp/import/{swift,rust}. koro-swift is expected next to this repository.
set -eu
books=$(cd "$1" && pwd)
cd "$(dirname "$0")/.."
out=$PWD/.tmp/import
rm -rf "$out/swift" "$out/rust" "$out/books"
mkdir -p "$out/swift" "$out/rust" "$out/books"

# Links named by the whole path: books of two folders can have one name.
find "$books" -name '*.epub' | while IFS= read -r book; do
    ln -s "$book" "$out/books/$(printf %s "${book#"$books"/}" | tr / _)"
done

cargo build --quiet --release -p koro-cli
swift build --quiet -c release --package-path tools/swift-import --scratch-path "$out/build"

find "$out/books" -name '*.epub' -print0 | xargs -0 -n 4 -P 4 "$out/build/release/swift-import" "$out/swift"
find "$out/books" -name '*.epub' -print0 | xargs -0 -n 1 -P 4 sh -c \
    'target/release/koro-cli import --dump "$1" > "$0/$(basename "$1").txt" 2>&1 || true' "$out/rust"

same=0
different=0
for file in "$out"/swift/*.txt; do
    if cmp -s "$file" "$out/rust/$(basename "$file")"; then
        same=$((same + 1))
    else
        different=$((different + 1))
        echo "differs: $(basename "$file" .txt)"
    fi
done
echo "$same the same, $different different"
