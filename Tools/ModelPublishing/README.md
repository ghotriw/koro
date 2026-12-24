# Publish a model pack

Run commands from the Koro repository root. For a normal app build, follow
[Build from source](../../docs/development.md#build-from-source).
The app downloads Kokoro and Phonon at runtime. Most of this guide covers Kokoro.
For Phonon, see [Phonon](#phonon).

## What goes where

- [prepare.sh](Kokoro/prepare.sh) pins the upstream Core ML models, voices and
  runtime files. [export_t256.sh](Kokoro/export_t256.sh) pins the exporter and
  original Kokoro weights for the two long-input duration models.
- `ModelPacks/kokoro/` holds local sources. [assemble.sh](Kokoro/assemble.sh)
  replaces `.tmp/packs/kokoro/` with the release files and a copy of the
  [model card](Kokoro/model-card.md) and the [license](../../LICENSES/Apache-2.0.txt).
  Keep both directories out of Git.
- [Hugging Face](https://huggingface.co/ghotriw/koro-kokoro-coreml) hosts the
  public pack. The app reads the [manifest](../../Koro/ModelManifests/kokoro.modelpack.json)
  committed in Koro. It pins the **published HF commit** and lists each file's
  path, byte count and SHA-256. The upstream revision in `coreml/revision.txt`
  identifies the source models and cannot be used as the app's download revision.

## Prerequisites

Install Xcode with the macOS 27 SDK, Git, curl and Python 3.
Make sure `python3.12` or `python3.11` is on `PATH`. The default
`python3` can differ. The scripts create local environments for coremltools
8.3 and the PyTorch 2.5 export. Allow several GiB for sources, environments,
builds and temporary copies.

```sh
xcrun --find coremlcompiler
python3.12 --version || python3.11 --version
```

Only publishing requires the Hugging Face CLI and write access.

## Optional clean build

For a first build in a fresh checkout, skip this section. To test from scratch
in an existing checkout, move the local inputs and outputs aside. This also
preserves the previous t256 pair, which can differ byte for byte after export.
The backup includes the local exporter checkout. The last path in the loop
covers older checkouts where `prepare.sh` would otherwise reuse models from
the Swift package.

```sh
(
    set -e
    mkdir -p .tmp
    backup=$(mktemp -d .tmp/kokoro-backup.XXXXXX)
    echo "Backup: $backup"
    for path in ModelPacks/kokoro .tmp/packs/kokoro .tmp/kokoro \
        .tmp/kokoro-82m .tmp/kokoro-coreml-6b3bbac .tmp/kokoro-t256 \
        .tmp/kokoro-t256-venv .tmp/coremltools \
        Packages/KoroKokoro/Sources/KoroKokoro/Models/coreml
    do
        [ -e "$path" ] || continue
        mkdir -p "$backup/$(dirname "$path")"
        mv "$path" "$backup/$path"
    done
)
```

This leaves compiled Core ML caches and the committed manifest intact.
Reclaim the backup space once you have verified the new release.

## Prepare, build and verify

```sh
./models.sh prepare kokoro
./models.sh build kokoro
./models.sh verify kokoro
```

1. Preparation reuses complete inputs, downloads missing assets, merges
   decoder-pre, both folded generators and the hybrid generator, and exports
   t256 if needed. It compiles the merged packages and checks their functions.
2. Assembly checks the required files and voice sizes. Compare the payload
   file count, total size and voice list with the previous release's manifest.
   Investigate unexpected differences before publishing. The model card
   and the license are uploaded with the pack and excluded from the manifest.
3. Verification runs the KoroKokoro tests against the assembled folder,
   including duration support and both folded variants for 3, 7, 10, 15
   and 30 seconds. The render test is opt-in.

For the model layout and device selection rules, see
[KoroKokoro](../../Packages/KoroKokoro/README.md#model-set).

## Render speech before release

```sh
KORO_RENDER_PACK="$PWD/.tmp/packs/kokoro" \
KORO_RENDER_OUT="$PWD/.tmp/render-check" \
swift test --package-path Packages/KoroKokoro \
  --filter renderFixedInputsWithOneModelSet
```

Look for eight render lines across `path=hybrid` and `path=folded`. Check
the reported buckets and audio durations for both short and long inputs.
The test checks the generator path and saves raw Float32 audio in
`.tmp/render-check/`. It does not assess sound quality or exercise native
`sin` on an iPhone. For local Mac Debug playback, copy the assembled pack
inside the app's sandbox container and set `KORO_MODEL_KOKORO_DIR` to that
copy's absolute path in the scheme.

## Publish and pin the release

Check the destination in [models.sh](../../models.sh). Fork maintainers
should set their own public model repository. **Publishing deletes remote
files absent from the assembled folder.** Review the model card and make
changes in the sources because publishing rebuilds the folder.

```sh
hf auth login       # skip if already signed in with write access
hf auth whoami
./models.sh publish kokoro
```

The command assembles the prepared sources, reruns the package tests and
uploads the folder. [publish_model.sh](publish_model.sh) compares local
files with the uploaded commit using HF metadata. It writes the manifest
only after the comparison succeeds. Look for `matches … files` and
`Wrote Koro/ModelManifests/kokoro.modelpack.json`.

To repeat the comparison without uploading or rewriting the manifest, use
the full 40-character HF commit from the upload URL or read the current pin:

```sh
manifest=Koro/ModelManifests/kokoro.modelpack.json
revision=$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["revision"])' "$manifest")
./models.sh verify kokoro "$revision"
```

Check the repository and revision against the upload URL. Commit the manifest
after verification succeeds.

```sh
git add Koro/ModelManifests/kokoro.modelpack.json
git diff --cached -- Koro/ModelManifests/kokoro.modelpack.json
git commit -m "Pin published Kokoro model pack" -- Koro/ModelManifests/kokoro.modelpack.json
```

## Test the download on a physical iPhone

Build the app with the new manifest. Use a test installation with no Kokoro
pack installed. Leave the local model override unset.

- In **Settings → Speech Models**, start the download, cancel it and resume.
  Background the app during transfer. Check that verification finishes.
- Generate speech for a short paragraph and a longer passage. Listen for
  glitches and check seeking and word highlighting. Repeat offline.
- Delete the installed pack and confirm saved audio still plays. Start a new
  download, pause it, delete the incomplete download and download again.
- Record the device, OS, HF revision and results. When using the folded
  generator, iPhones before A17 Pro prefer the polynomial variant.
  To test native `sin`, use an iPhone with A17 Pro or newer and confirm
  the run uses the folded generator.

## Update or roll back

When changing upstream pins, review the source lists in
[coreml-files.txt](../../Packages/KoroKokoro/coreml-files.txt) and
[pack-extra-files.txt](../../Packages/KoroKokoro/pack-extra-files.txt)
and update the model card. Use a clean build when changing the exporter,
weights or merge logic. Preparation can otherwise reuse the old t256 pair
or merged packages. Repeat verification, rendering and device testing.

To roll back, restore a known-good manifest from Koro’s Git history.
Check that its HF revision remains public and compatible with the current
engine. Review the diff, commit the restored manifest and rebuild the app.

```sh
git log --oneline -- Koro/ModelManifests/kokoro.modelpack.json
# Replace GOOD_KORO_COMMIT with the chosen Koro commit.
git restore --source=GOOD_KORO_COMMIT -- Koro/ModelManifests/kokoro.modelpack.json
git diff -- Koro/ModelManifests/kokoro.modelpack.json
```

Keep older HF revisions available for released apps. Moving the HF branch
alone cannot change a revision already bundled in an app.

## Troubleshooting

- **Unexpectedly large pack.** Check that coremltools loaded and the merge
  ran. `KORO_KOKORO_MERGE=0` skips merging separate inputs. It cannot undo
  an existing merge.
- **Conversion warnings.** If the exporter reports tracing, integer
  narrowing or overflow warnings, check that both t256 packages compiled.
  Render long inputs and listen to the result before release. Investigate
  new warnings or changes in output.
- **Skipped render test.** Set both render variables in the command above.
  A successful ordinary verification alone does not run synthesis.
- **Upload warning or missing manifest.** A large-folder warning can precede
  a successful upload. If an HF commit exists, verify its full hash against
  the unchanged local pack before retrying. Check public access and any
  reported file differences. Verification alone never writes a manifest.

## Phonon

The Phonon pack is a Core ML export of
[gradium/phonon-40m-en](https://huggingface.co/gradium/phonon-40m-en) with the
English narrator voices (not the `characters` ones) of [gradium/phonon-voices](https://huggingface.co/gradium/phonon-voices).
[prepare.sh](Phonon/prepare.sh) pins the checkpoint, the voice catalog and the
xn-ptts tag that matches the `ptts` package version in `Koro.xcodeproj`. It exports
into `ModelPacks/phonon/` with the alignment head and shift `ptts` publishes for the
checkpoint. Preparation needs [Rust](https://rustup.rs) and a Hugging Face token
that has accepted the checkpoint's terms (`hf auth login` or `HF_TOKEN`). The first
run builds the exporter and takes a few minutes. Later runs reuse the export until
a pin changes. An export left in `PhononAssets/phonon-40m-en` by older checkouts
is moved over when its pins match.

```sh
./models.sh prepare phonon
./models.sh build phonon
./models.sh verify phonon
```

Assembly and verification check every file against the sizes and SHA-256 hashes in
`bundle.json`, and that the export carries word timestamps (`alignment`) and the
speaking rate (`duration_delta`). They do not run the model. Check speech in the
app before publishing: copy `.tmp/packs/phonon` inside the Mac app's sandbox
container and set `KORO_MODEL_PHONON_DIR` to that copy in the scheme. Generate a
short paragraph and a longer passage, then check playback, seeking and word
highlighting.

Publish and pin it like Kokoro, with `phonon` as the id. The pack goes to
[ghotriw/koro-phonon-40m-en-coreml](https://huggingface.co/ghotriw/koro-phonon-40m-en-coreml)
with [the model card](Phonon/model-card.md), and the manifest to
`Koro/ModelManifests/phonon.modelpack.json`. The pack is shared under the
checkpoint's CC BY-NC 4.0 license, and its voices under Apache-2.0. Assembly adds both texts as
`LICENSE` and `LICENSE-voices`. Keep the card's attribution and list of changes
current when a pin changes.

```sh
./models.sh publish phonon
```

On first use the app compiles the Core ML models next to the installed pack. Deleting
the pack removes them too. Then test the download on a physical iPhone as for Kokoro.
