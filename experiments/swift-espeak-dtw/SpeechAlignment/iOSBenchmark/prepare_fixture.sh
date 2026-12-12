#!/usr/bin/env bash
set -euo pipefail

if [[ $# -lt 4 || $# -gt 5 ]]; then
  echo "Usage: $0 SOURCE_AUDIO REFERENCE_WAV TRANSCRIPT.txt MARKS.tsv [OUTPUT.zip]" >&2
  exit 2
fi

source_audio="$1"
reference_wav="$2"
transcript="$3"
marks="$4"
output_zip="${5:-$PWD/speech-alignment-ios-fixture.zip}"

for input in "$source_audio" "$reference_wav" "$transcript" "$marks"; do
  if [[ ! -f "$input" ]]; then
    echo "Input file not found: $input" >&2
    exit 1
  fi
done

work_dir="$(mktemp -d "${TMPDIR:-/tmp}/speech-alignment-ios-fixture.XXXXXX")"
trap 'rm -rf "$work_dir"' EXIT
fixture_dir="$work_dir/SpeechAlignmentFixture"
mkdir -p "$fixture_dir"
cp "$source_audio" "$fixture_dir/source.${source_audio##*.}"
cp "$reference_wav" "$fixture_dir/reference.wav"
cp "$transcript" "$fixture_dir/transcript.txt"
cp "$marks" "$fixture_dir/marks.tsv"
ditto -c -k --sequesterRsrc --keepParent "$fixture_dir" "$output_zip"
echo "Wrote $output_zip"
