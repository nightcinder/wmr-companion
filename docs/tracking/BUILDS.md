# Build matrix: tracking flavors

Companion app Android builds. Source: `apps/wmr_companion_app/tool/build_flavor.sh`,
`apps/wmr_companion_app/tool/install_unity_export.sh`,
`apps/wmr_companion_app/android/app/build.gradle.kts` and
`apps/wmr_companion_app/android/settings.gradle.kts`. No VITURE or XREAL build has
run on hardware; for those vendors these are compile/packaging facts only. The
Android XR runs that exist are listed in the Hardware row.

## Last documented release: v0.3.26 unified APK

| Item | Value |
|---|---|
| Tag / commit | `v0.3.26` (release tag) at `dedc41d69bb1b8c036d0121b76088fa8f5ca05d5` |
| App version | `0.3.26+34` (`versionName 0.3.26`, `versionCode 2034` for `arm64-v8a`) |
| Artifact | `wmr-companion-0.3.26-unified-arm64-v8a.apk`, 431,284,283 B, SHA-256 `6bcc78c7d099e283aff3dc8b8cca6f69be541fe8ad76a8b167750a4a7139dfa9` |
| Flavor | `unified`, linking one shared `unityLibrary` with VITURE 0.9.0 and XREAL 3.1.0; the vendor is selected at runtime |
| Unified or fallback | Truly unified. Per-vendor build flavors were dropped in 0.3.2; `unified` is the only published flavor |
| Signing | Project release key (`CN=WMR Companion`); signed by CI on `v*` tags |
| Hardware | **Not run on a VITURE or XREAL device**; vendor dispatch, tracking rates and permissions are unverified. Android XR runs exist: the 0.3.15 and 0.3.16 builds ran on a Google Aura headset, and the 0.3.27 build at `8ff1265` made the 2026-11-29 capture, all for pose-filter captures (`../runs/sheets/pose-filter.md`) |
| Licence gate | Pinned `unity-export-1.4` (SHA-256 `da077615c7925a37fea7c41f8815ff2ff25e760b7c5c4be3c04f84a7467bfae3`), read from the private `nightcinder/viture-sdk` since ONYX-98; owner approved SDK redistribution |

Latest pre-release: [`v0.3.27-rc.5`](https://github.com/nightcinder/wmr-companion/releases/tag/v0.3.27-rc.5),
pre-release tag at `dd08090b4e308b25dfb48bb848c480039d3c1f89`, published 2026-11-30, app
version `0.3.27+35`. Its artifact is `wmr-companion-0.3.27-rc.5-unified-arm64-v8a.apk`,
431,480,891 B, SHA-256 `1f310df27a6babef0a49f46ad4c648155922e37a4b7c828ee118d1c0164f0dd9`.

Release notes: [`v0.3.26`](https://github.com/nightcinder/wmr-companion/releases/tag/v0.3.26)
and [`v0.3.25`](https://github.com/nightcinder/wmr-companion/releases/tag/v0.3.25).
v0.3.26 is the signed (project-key) cut at commit `dedc41d`. It makes the Wi-Fi
transport detect a half-open TCP connection: when a pong misses the liveness
timeout, the transport closes the stalled socket and fails the session over to BLE
(ONY-1476). It keeps the 0.3.19 pure-Dart LAN discovery and the
`CompositeBleTransport` TCP-to-BLE fallback, the 0.3.17 Semgrep, gitleaks and
Dependabot scans, the six-run pose-filter corpus, the 0.3.16 Android XR gate and
vendor-player guard, the 0.3.15 six-run pose capture protocol, and the 0.3.14
`unity-export-1.4` head-pose path. It also carries the CI scanning with CodeQL,
OSV and MobSF that arrived in 0.3.19. `CHANGELOG.md` lists the pre-release changes
since v0.3.26 under `0.3.27+35`.

Host-side pre-flight (no device): `python3 apps/wmr_companion_app/tool/check_unified_apk.py <apk>`
checks the merged permissions, both Unity runtimes and their versions, the vendor
metadata and the tracking/session classes in the dex. The `release-unified` job
runs it on every `v*` tag build before it publishes, so the v0.3.26 and v0.3.27
pre-release APKs passed it. The last pass written up in these docs is on the
v0.3.12 artifact ([PREFLIGHT.md](PREFLIGHT.md)). The open gaps are listed there.

## Release signing

Release APKs use the project-owned RSA-4096 key (`CN=WMR Companion`), not the
Android debug key. Configure `apps/wmr_companion_app/android/key.properties` or
the `WMR_RELEASE_*` environment variables; debug builds keep the debug key. Key
storage, the offline backup procedure, `apksigner` verification and the
versionCode bump are documented in [RELEASE_SIGNING.md](../RELEASE_SIGNING.md).

## Flavors

| Flavor | `--dart-define` | Unity export linked | What it ships |
|---|---|---|---|
| `base` | `WMR_ANDROID_XR_TRACKING=true`, `WMR_VITURE_TRACKING=true`, `WMR_XREAL_TRACKING=true` | none | Android XR, emulator, BLE/3DoF; every Dart adapter exists, but with no Unity runtime linked VITURE reports the 3DoF fallback and XREAL reports typed `unavailable` |
| `unified` | `WMR_ANDROID_XR_TRACKING=true`, `WMR_VITURE_TRACKING=true`, `WMR_XREAL_TRACKING=true` | `android/unity/unified/unityLibrary` (required for a real unified APK) | one shared Unity UaaL runtime that selects VITURE or XREAL at runtime; with no export, VITURE reports the 3DoF fallback and XREAL reports typed `unavailable` |

The per-vendor `viture` and `xreal` flavors are retired; only the
unified APK ships and there is no per-vendor flavor to build.

`unified` requires Android 13 (API 33) when the VITURE runtime is linked, because
`VitureUnityXR.aar` in the export declares `minSdk 33`.

## Why there is only one Unity export

- Only one `UnityPlayer` can run in a process (Unity as a Library restriction).
- The Gradle build links at most one `unityLibrary`, and only the `unified`
  flavor depends on it (`settings.gradle.kts` includes the module only when
  `android/unity/unified/unityLibrary` exists).
- A leftover per-vendor export under `android/unity/viture` or
  `android/unity/xreal` fails configuration with "retired per-vendor Unity
  export"; delete it.
- Each vendor SDK contributes its own native libraries, XR loader and manifest
  entries; the supported way to get both vendors into one APK is the unified export.

A missing Unity export is not an error: `unified` still builds; VITURE reports
the 3DoF fallback and XREAL reports `unavailable` when asked to start.

## Unified Unity library 

`packages/wmr_tracking_unity` puts one Unity 6000.0 project and one
`WmrTrackingRelay` in front of both vendor bridges. `configure`/`start` carry
`"vendor":"viture"` or `"vendor":"xreal"`; only that vendor's bridge and XR loader are
selected, and the per-vendor relay JSON is unchanged. The 0.2.1 export migrated the
vendors to VITURE 0.9.0 / XREAL 3.1.0.

The `unified` app flavor links that shared export from
`android/unity/unified/unityLibrary` only. To build it:

1. In `packages/wmr_tracking_unity/unity`, with both proprietary SDKs imported, choose
   **WMR > Export unified unityLibrary**. Exporting needs Unity 6000.0.27f1 and the
   vendors' SDK terms; the export is gitignored and is never committed to this
   repository or published: approved exports are kept in the private
   `nightcinder/viture-sdk` ([RELEASE_SIGNING.md](../RELEASE_SIGNING.md)). The
   configuration step pins **Graphics APIs = OpenGLES3 only**: VITURE's display
   provider is EGL/OpenGL ES only, and a Vulkan player null-derefs in
   `VitureDisplayProvider::GfxThread_Stop` when hand tracking starts.
   The unified bridge is embedded in Flutter, so the runtime gate always starts
   VITURE's input and hand subsystems without the display subsystem, because the
   display provider would take over the host activity; the input
   subsystem is what drives 6DoF head pose. The pinned
   `unity-export-1.4` was built from merge commit `35d8015` (Unity
   subtree identical to `main` at `94573b2`) and carries both the hand-only gate
   and the input start; `unity-export-1.3` carries the gate but predates the
   input start, so it stays at 0DoF; `unity-export-1.2` and earlier still
   start the display. A non-GLES3
   player also runs hand-only instead of taking the Vulkan stop path.
2. Install and normalise the export from `apps/wmr_companion_app`:

   ```sh
   tool/install_unity_export.sh unified path/to/unityLibrary.zip
   ```

   The installer treats the input as immutable and rewrites only its copy: it removes
   the missing `../shared/keepUnitySymbols.gradle` include, remaps `:unityLibrary` and
   `:unityLibrary:xrmanifest.androidlib` to `:unityLibraryUnified`, replaces the
   absolute `ndkPath`, fixes `unityStreamingAssets`, rewrites AAR dependencies for AGP 9
   and patches Unity's `buildIl2Cpp` helper for Gradle 9. See
   `apps/wmr_companion_app/android/unity/README.md` for the full list and the manual
   copy steps. `tool/test_unity_export_install.sh` tests this without Unity.
3. Build:

   ```sh
   tool/build_flavor.sh unified --debug
   ```

No export is needed for CI: `tool/build_flavor.sh unified` still builds; VITURE
reports the 3DoF fallback and XREAL reports `unavailable`. The 0.2.1 release installed the owner export
(SHA-256 `945bd42…`), which carried both vendor runtimes in one `unityLibrary`.

## Commands

```bash
cd apps/wmr_companion_app
tool/install_unity_export.sh unified path/to/unityLibrary.zip
tool/build_flavor.sh base
tool/build_flavor.sh unified
```

Extra arguments pass through to `flutter build apk` (e.g. `--release`). APKs land in
`apps/wmr_companion_app/build/app/outputs/flutter-apk/`.

## Unknowns

- The 0.2.1 unified APK has **not** run on a VITURE or XREAL device. Runtime vendor
  selection, permissions and the two SDKs coexisting in one process are unverified.
- Vendor head/hand update rates are unpublished (`maxHeadRateHz: 0`, `maxHandRateHz: 0`).
- Android permissions the VITURE/XREAL Unity runtimes need beyond `android.permission.CAMERA`
  are not documented.
- No per-vendor flavor remains to run on target hardware.
