# Model packs

The apps download their models from Hugging Face. Each pack is pinned to one commit by a manifest in
`crates/koro-work/manifests`, with the size and SHA-256 of every file.

| Pack | Repository | Manifests |
|---|---|---|
| `phonon-apple` | [koro-phonon-40m-en-coreml](https://huggingface.co/ghotriw/koro-phonon-40m-en-coreml) | `phonon-apple.json` |
| `phonon-cpu` | [koro-phonon-40m-en-cpu](https://huggingface.co/ghotriw/koro-phonon-40m-en-cpu) | `phonon-cpu.json` |
| `aligner` | [koro-aligner-en](https://huggingface.co/ghotriw/koro-aligner-en) | `aligner-apple.json`, `aligner-cpu.json` |

```sh
scripts/model-packs/packs.sh prepare PACK        # gets the sources into .tmp/model-sources
scripts/model-packs/packs.sh build PACK          # puts the pack together in .tmp/packs and checks it
scripts/model-packs/packs.sh publish PACK        # builds it, uploads it, and writes its manifests
scripts/model-packs/packs.sh pin PACK COMMIT     # writes the manifests for a commit that is there, if it is the same as the build
```

- The sources are pinned at the top of `packs.py`. Phonon is gated: accept its terms on
  [its page](https://huggingface.co/gradium/phonon-40m-en) and log in with `hf auth login`. To publish, the login needs write access.
- `phonon-apple` is exported to Core ML by xn-ptts, which takes some minutes and Rust. The published commit has 37 voices; the next
  one will have the 25 narrators the apps offer. The aligner needs Xcode, to compile its model.
- Only `publish` changes anything outside this Mac. The cards and licenses are uploaded with a pack; the apps do not load them.
- Another model needs another version in `VERSIONS`: audio made with the old one is then outdated. Files that are only packed anew
  keep it.

The pack of Kokoro is not here. Its tools are in koro-swift, `Tools/ModelPublishing`, until Koro has that engine again.
