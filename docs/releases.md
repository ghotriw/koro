# Release rehearsals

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
`scripts/apple-core.sh` afterwards to restore all destinations for development.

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
Only those checks cache downloads. Release jobs start fresh. The Apple jobs use the same `xcode-27` runner label as koro-swift.

Before the first rehearsal, configure the GitHub environment `android-release` to allow only tags matching
`v*` and restrict who can create those tags. Store the three credentials above as environment secrets
and the base64-encoded keystore as `KORO_KEYSTORE_BASE64`. Keep these out of repository-wide secrets.
Only the signing job uses this environment. It downloads the unsigned artifact on a fresh runner
and runs apksigner without invoking Gradle or Cargo.

Once the workflow is on the default branch and a tag containing it exists, dispatch it on that tag, e.g.
`gh workflow run release.yml --ref v0.1.0-beta.1`. A branch dispatch skips the jobs.
After the checks pass, the three builds upload Actions artifacts. Nothing is published to GitHub Releases.

Before enabling publication, verify the builds on devices, include third-party notices, attest the final archives
and generate notes from the commits since the previous release. Keep publishing rights in a separate job.
