# Releases

Rust is pinned in `rust-toolchain.toml`. Install the extra targets on each build host with
`rustup target add` (the lists are in `.github/actions/setup/action.yml`). Use an Apple silicon Mac with
Xcode 27 and XcodeGen for the Apple apps. Android uses the SDK and NDK versions listed in the same action,
with JDK 17 or later. On Linux set `ANDROID_HOME`, `ANDROID_NDK_HOME` and `JAVA_HOME`.

## Build locally

From a clean, full checkout at a release tag, run one command per platform.

```sh
scripts/release.sh macos
scripts/release.sh ios
scripts/release.sh android
```

For a rehearsal without a tag, pass the version explicitly, e.g. `scripts/release.sh macos v0.1.0-beta.1`.
The Apple commands replace the same generated framework. Run them in sequence and run
`scripts/apple-core.sh` (or `scripts/build-apple.sh macos` to build the app too) afterwards to restore all destinations for development.

The tag is `vX.Y.Z` or `vX.Y.Z-beta.N`. The file name and Android version include the prerelease suffix.
Apple's short version has only the three numbers. Both build numbers come from `git rev-list --count HEAD`.
Keep the history of main intact and check the ordering by hand for releases from divergent branches.
Two tags at one commit have the same build number.

Each directory under `target/release-apps/` has a platform package, its SHA-256 checksum and separate
symbols for crash reports. Keep the symbols for the exact build. The Mac ZIP holds an ad hoc signed app
without notarization. The IPA needs signing by a sideloader. The APK is for arm64.

## Android signing

Keep the keystore outside the checkout and back it up with its credentials. Build without credentials. For the separate signing command only,
provide an absolute path in `KORO_KEYSTORE` and set `KORO_KEY_ALIAS`, `KORO_STORE_PASSWORD` and
`KORO_KEY_PASSWORD`. Ordinary development builds use the debug key.

```sh
scripts/sign-android.sh target/release-apps/Koro-0.1.0-android/Koro-0.1.0-android-unsigned.apk
```

This writes the signed APK and its checksum alongside the unsigned file. Distribute only the signed APK.

For an update test, install two successive APKs signed with the same permanent key on a test device.
Open a book in the first, install the second in place and check the library and reading position.
An existing debug installation uses a different certificate. Do not uninstall a copy with books to keep.

## GitHub Actions

Branch pushes and pull requests from forks run the three parts of `scripts/check.sh` in parallel. A new push cancels the previous run.
The checks cache dependency downloads. The Apple and Android checks also cache the compiled core and generated bindings
before running the app tests. Release jobs start fresh. The Apple jobs use the same `xcode-27` runner label as koro-swift.

Before the first release, configure the GitHub environment `android-release` to allow only tags matching
`v*` and restrict who can create those tags. Store the three credentials above as environment secrets
and the base64-encoded keystore as `KORO_KEYSTORE_BASE64`. Keep these out of repository-wide secrets.
Only the signing job uses this environment. It downloads the unsigned artifact on a fresh runner
and runs apksigner without invoking Gradle or Cargo.

## Prepare a draft

In GitHub Actions choose **Prepare release → Run workflow**, select `main` and enter the full version,
e.g. `v0.1.0-beta.2` or `v0.1.0`. The equivalent command is
`gh workflow run release.yml --ref main -f version=v0.1.0-beta.2`.

There are two runs for one request. **Tag** creates a lightweight tag at the selected commit of main
and dispatches **Build** on that tag so that only tag runs have access to Android signing.
The first run needs permission to create tags and dispatch workflows. Check the second run for the result.
It runs CI, builds all three packages and signs Android. A separate job checks the SHA-256 sums and
creates a draft with the Mac ZIP, unsigned IPA, signed APK and their checksums. Symbols stay in Actions.
Beta drafts have the pre-release box checked. Publication is always manual.

The draft groups non-merge commit subjects since the nearest earlier version tag, including beta tags.
When several versions share a commit, the highest version below the requested one wins. Promoting an
unchanged beta to stable therefore reports no new changes. The first release includes the full history.
Breaking changes come first, then features, fixes and other changes. Review the notes before publishing,
especially if a previous tag was never released.
Run `python3 scripts/release-notes.py v0.1.0` to preview that version at HEAD and `scripts/test-release.sh` to test
draft preparation offline.

For a transient failure, rerun failed jobs in **Build**. If dispatch failed, rerun **Tag** at the same
commit. The workflow never moves an existing tag. Use a new version for a corrected commit. An existing
draft or release stops draft creation. If an upload was interrupted, inspect the draft and its assets
before retrying.

Before publishing, verify the builds on devices, include third-party notices and attest the final archives.
