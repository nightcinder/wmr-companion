# Release signing (key rotated once)

External-tester APKs are signed with a project-owned key so that every build
installs over the previous one and `apksigner` reports a single, stable
certificate instead of `CN=Android Debug`.

The key was regenerated before any tester build was
distributed: its store and key passwords were not recoverable, so every release
build failed at signing. The current key uses a random store password and a
separate key password, both kept in Paperclip secrets. Two release APKs from
this key install over each other; any build signed with another key (a debug
APK, or a release APK from a throwaway keystore) must be uninstalled once, as
described in [Installing a release APK](#installing-a-release-apk).

## Key facts

| Item | Value |
|---|---|
| Keystore | `apps/wmr_companion_app/android/wmr-release.keystore` (gitignored, never committed) |
| Format | JKS (keeps a distinct key password; PKCS#12 will reuse the store password) |
| Alias | `wmr-companion` |
| Algorithm | RSA 4096-bit |
| Validity | 10,000 days (2026-10-29 to 2054-03-16) |
| Package | `com.onyxlens.wmr_companion` |
| Certificate SHA-256 | `BD:AA:32:B5:1A:D3:AF:D2:67:D0:F8:0F:28:A4:73:B8:53:19:F8:C3:7E:26:28:9C:F1:DC:1F:F7:CF:AA:E2:56` |
| Password secrets | store password: Paperclip `wmr-companion/release-store-password`; key password: Paperclip `wmr-companion/release-key-password` |

The keystore file is attached to the task for the owner's offline
backup (the attachment is the superseded first key). It is not part of
the repository.

## Configuration

`apps/wmr_companion_app/android/app/build.gradle.kts` reads
`apps/wmr_companion_app/android/key.properties` (gitignored):

```properties
storeFile=../wmr-release.keystore
storePassword=<store password>
keyAlias=wmr-companion
keyPassword=<key password>
```

Each value can instead come from an environment variable, which is the CI path:

| Property | Environment variable |
|---|---|
| `storeFile` | `WMR_RELEASE_STORE_FILE` (relative paths resolve from `android/app`) |
| `storePassword` | `WMR_RELEASE_STORE_PASSWORD` |
| `keyAlias` | `WMR_RELEASE_KEY_ALIAS` |
| `keyPassword` | `WMR_RELEASE_KEY_PASSWORD` |

`key.properties` wins over the environment when both exist.

Signing rules:

- **debug** builds (and `flutter run`) keep the Android debug key; no project
  keystore is needed.
- **release** builds require all four values. If any is missing the build stops
  with `Release signing is not configured` and lists the missing properties. It
  never falls back to the debug key.

## Build and verify

```sh
cd apps/wmr_companion_app
tool/build_flavor.sh unified --release
"$ANDROID_HOME"/build-tools/<version>/apksigner verify --print-certs \
  build/app/outputs/flutter-apk/app-unified-release.apk
```

Expected certificate:

```text
Signer #1 certificate DN: CN=WMR Companion, OU=Android, O=OnyxLens, C=US
Signer #1 certificate SHA-256 digest: bdaa32b51ad3afd267d0f80f28a473b85319f8c37e26289cf1dc1ff7cfaae256
```

A release APK signed by the debug key (`CN=Android Debug`) is a regression.

## Installing a release APK

Android replaces an installed app only when the new APK is signed with the same
key. Otherwise the package installer stops with the generic **"Something went
wrong"** dialog and `adb` reports:

```text
INSTALL_FAILED_UPDATE_INCOMPATIBLE: Existing package
com.onyxlens.wmr_companion signatures do not match newer version; ignoring!
```

That is not a broken download because `SHA256SUMS` matches. If a phone has a
debug build, uninstall the app once before you install the release build.
Debug builds come from `flutter run`, CI debug artifacts, or locally signed builds.
Debug and release builds use different keys:

```sh
adb uninstall com.onyxlens.wmr_companion
adb uninstall --user 10 com.onyxlens.wmr_companion   # work profile, if present
adb install --user 0 wmr-companion-X.Y.Z-unified-arm64-v8a.apk   # personal profile only
```

Debug builds after 0.3.3 use the `com.onyxlens.wmr_companion.debug` package
identifier. You can keep debug and release builds installed on the same device.
Release APKs share one signing key and update in place.

## In-app updates and package verification

The Android app can update itself when GitHub publishes a new release.

The Connect screen shows an update banner when a newer version exists. You can also
select **Check for updates** in the application menu. Select **Update app** (or
**Install update** after a manual check) to start the update process.

In-app self-updates use two verification steps:

1. The client downloads `SHA256SUMS` and the release APK over HTTPS. It makes sure that
   the SHA-256 digest of the downloaded file matches the value in `SHA256SUMS`.
   If the digest does not match, the app deletes the file and cancels the install.
   Document requests time out after 8 s. The APK download allows 30 s for
   response headers and 30 s of body inactivity, with no overall cap so a slow
   but progressing download can finish. On a timeout the app aborts the
   request, deletes any partial file, and reports an update failure so the user
   can retry.
2. The app passes the verified APK to Android `PackageInstaller`. The operating system
   makes sure that the signing certificate of the APK matches the installed app.
   If the certificates do not match, Android blocks the update with
   `INSTALL_FAILED_UPDATE_INCOMPATIBLE`.

Android requires the one-time **Install unknown apps** permission before an app can
install packages.

If the permission is not granted, selecting the update button opens the Android system
permission screen. The button on the banner then changes to **Allow installs**.

On a phone, tap the switch to allow installs from WMR Companion. Tap Back to return
to the application.

The VITURE Pro Neckband has no touchscreen and no physical D-pad:

1. Press Volume Up or Volume Down to move focus to the toggle.
2. Hold Volume Down to turn on the toggle.
3. Hold Volume Up to return to WMR Companion.

You can also use headgaze. Press `Settings + Power` to turn on headgaze. Look at the
toggle and press Volume Down to select. Press Volume Up to go back. You can also use
the phone Neckband Remote application.

After you grant the permission, select **Allow installs** to start the download. Android shows the
system install dialog. Select Update to finish the installation.

For Raspberry Pi bridge update checks and pre-release installs, read [Bridge update checks and pre-release installs](BRIDGE_UPDATES.md).

## CI release: tag to downloadable APK 

Pushing a `v*` tag runs one build job in `.github/workflows/ci.yml`; no local
build is needed. Only an admin can create, move or delete a `v*` tag (ruleset
`Release tags`). The job then waits until the owner approves it: open the run,
select **Review deployments**, tick `release` and approve. A rejected run
publishes nothing. After approval the job decodes the keystore, checks the APK
with `apksigner`, and attaches the assets to that tag's GitHub Release. `release-checksums` then
writes one `SHA256SUMS` covering the published APKs.

CI publishes only the `unified` flavor. `base` remains buildable locally with
`tool/build_flavor.sh`, but it has no release path. The per-vendor
`viture`/`xreal` flavors are retired.

| Job | Flavor | Build |
|---|---|---|
| `release-unified` | `unified` | downloads the approved export, `tool/install_unity_export.sh unified`, then `tool/build_flavor.sh unified --release --split-per-abi --target-platform android-arm64` |

`unified` is the artifact testers with VITURE or XREAL glasses install: one
APK links a single `unityLibrary` carrying VITURE 0.9.0 and XREAL 3.1.0 and
selects the vendor at runtime. The export is never committed to this repository
or built in CI. It carries VITURE's plugin, so it is private: it must not be a
release asset, a CI artifact or a cache entry here, and it travels only inside
the APK ([VITURE_SDK.md](VITURE_SDK.md)). `release-unified`
takes it from `unity-export/1.4/` in the private repository
`nightcinder/viture-sdk`, with the same read-only deploy key as `libglasses.so`,
and refuses it unless the SHA-256 of the rebuilt `unityLibrary.zip` is
`da077615c7925a37fea7c41f8815ff2ff25e760b7c5c4be3c04f84a7467bfae3` (the 
export, built from merge commit `35d8015` whose `packages/wmr_tracking_unity`
subtree is identical to `main` at `94573b2`, graphics APIs pinned to
OpenGL ES 3), runs `tool/check_unity_export.py`
on the zip to reject a stale export, one that still emits the `mono` stereo
mode, one built before the hand-only UaaL gate (`_embeddedUaaL`), or one
built before the input start (`VITURE input subsystem did not start`),
and runs `tool/check_unified_apk.py` on the arm64-v8a APK before
publishing. The Monado config key fetch is not optional: the job fails unless
the key is exactly 1024 bytes and is packaged in the APK.

To add an export, split the zip into parts below GitHub's file size limit in a
clone of `nightcinder/viture-sdk`, from a machine holding the zip:

```sh
mkdir -p unity-export/<version>
split -b 49000000 -d path/to/unityLibrary.zip unity-export/<version>/unityLibrary.zip.part-
(cd path/to && sha256sum unityLibrary.zip) > unity-export/<version>/SHA256SUMS
git add unity-export/<version> && git commit -m "Add unity-export-<version>" && git push
```

Then set `UNITY_EXPORT_VERSION` and `UNITY_EXPORT_SHA256` in
`.github/actions/unified-apk/action.yml`. To get an export back for a local
build, clone that repository and run
`cat unity-export/<version>/unityLibrary.zip.part-* > unityLibrary.zip`.

Secrets of the `release` environment (`Settings → Environments → release`):

| Secret | Value |
|---|---|
| `WMR_RELEASE_KEYSTORE_BASE64` | `base64 -w0 apps/wmr_companion_app/android/wmr-release.keystore` |
| `WMR_RELEASE_STORE_PASSWORD` | keystore store password |
| `WMR_RELEASE_KEY_PASSWORD` | key password from Paperclip `wmr-companion/release-key-password` |
| `VITURE_SDK_DEPLOY_KEY` | private half of the read-only deploy key of `nightcinder/viture-sdk` ([VITURE_SDK.md](VITURE_SDK.md)) |

The environment accepts only `v*` tags and has the owner as required reviewer.
Do not add these four as repository secrets: any workflow on any branch can read
a repository secret. GitHub cannot show a stored value again, so keep the
keystore and both passwords in the [offline backup](#offline-backup). For the
deploy key, make a new one instead of keeping a copy.

Pull requests get none of them. The release dex check runs the same build steps
with a throwaway key and a stand-in for the Unity export
(`tool/make_standin_unity_export.sh`). It proves:

- the keep rules for our own plugin classes, `UnityPlayer` and XREAL's
  `GlassesInitProvider`;
- that the app's manifest removes the launcher filters of the Unity and XREAL
  activities, and that those activities are not exported in the APK
  (`tool/install_unity_export.sh` already unexports them before the merge);
- that our own code adds no high-severity MobSF finding.

It does not prove the `com.viture` and `android.hardware.display` keep rules,
the merge of the vendor AAR manifests, or anything about the real vendor code
and `libglasses.so`. The tag run is the first to build those. A failure of its
APK check or MobSF gate stops the release before anything is published, but the
APK check does not test those two keep rules either.

The alias is fixed to `wmr-companion` in the workflow. `key.properties` wins
over the environment, so a tag build never picks up a local key.properties from
the checkout (it is gitignored anyway).

Release assets for tag `vX.Y.Z`:

```text
wmr-companion-X.Y.Z-unified-arm64-v8a.apk    # VITURE + XREAL glasses
SHA256SUMS
```

The standalone GATT latency probe was retired; the tag job no
longer builds or publishes a probe APK.

`wmr-companion-X.Y.Z-unified-arm64-v8a.apk` is the asset testers with VITURE or
XREAL glasses install.
The unified flavor is published for `arm64-v8a` only:
the approved export ships `arm64-v8a` natives, so a 32-bit or x86_64 unified
split would install without any Unity runtime and report VITURE and XREAL as
`unavailable`. The job fails if the unified APK is debug-signed, lacks a
`CN=WMR Companion` signer, or its certificate SHA-256 is not the one above, so a
green tag run means the published unified APK matches this document.

## Release body

`release-unified` renders the body from first-parent history with
`tool/release_notes.py`: one bullet per pull request merged since the last
published release (a squash commit subject ending in `(#123)`), plus the assets the
tag publishes. The body is written to the run summary and passed to
`gh release create --notes-file`; a re-run refreshes an existing release's
notes. The generator and its tests use no network, so `python3 -m unittest -v
tool/test_release_notes.py` runs in the normal `build` job.

A dry-run tag renders the same body without building or publishing:

```sh
git tag v0.3.7-dryrun <commit>
git push origin v0.3.7-dryrun
```

`release-notes-dryrun` prints the body to the run summary and uploads it as the
`release-notes` artifact. `release-unified` and `release-checksums` skip any
tag containing `-dryrun`, so a dry run cannot create a release. Delete the tag
when done:

```sh
git push origin :refs/tags/v0.3.7-dryrun
```

## Offline backup

Do this once now, then after any re-export of the keystore (key rotation).

1. Download `wmr-release.keystore` from the task attachment — the
    attachment is the superseded key — or copy it from
   `apps/wmr_companion_app/android/wmr-release.keystore`.
2. Copy it to **two** offline media in separate physical locations (for example
   two USB sticks or an encrypted archive on a disconnected drive). Do not keep
   the only copy in git, the build workspace, or a synced cloud folder.
3. Record both Paperclip passwords in the owner's password manager next to the
   backup entries. Name the entries `wmr-companion release store password` and
   `wmr-companion release key password`.
4. Verify each backup before storing it:

   ```sh
   keytool -list -v -keystore wmr-release.keystore -alias wmr-companion \
     | grep 'SHA256:'
   ```

   The fingerprint must match `BD:AA:32:B5:…:AA:E2:56` above.
5. Record the backup date and locations in the owner's password-manager entry.

Losing this keystore means installed testers cannot receive an in-place update
from a new key: Android rejects an APK whose signing certificate changed unless
the old app is uninstalled first. Treat the backup as a release blocker.

## versionCode bump

Android requires a strictly increasing `versionCode` for every distributed APK.
The app version lives in `apps/wmr_companion_app/pubspec.yaml`:

```yaml
version: 0.3.7+12   # versionName 0.3.7, versionCode 12
```

Before building a new tester APK, increment the build number after `+`
(`0.3.7+12` → `0.3.7+13`) and commit that change with the release PR. Also bump
`versionName` when the user-facing version changes. `flutter build` maps these
to Android `versionName`/`versionCode`; confirm with:

```sh
"$ANDROID_HOME"/build-tools/<version>/aapt dump badging \
  build/app/outputs/flutter-apk/app-unified-release.apk | grep package:
```