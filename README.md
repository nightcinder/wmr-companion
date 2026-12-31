# wmr-companion

[![CI](https://github.com/nightcinder/wmr-companion/actions/workflows/ci.yml/badge.svg)](https://github.com/nightcinder/wmr-companion/actions/workflows/ci.yml)
[![security](https://github.com/nightcinder/wmr-companion/actions/workflows/security.yml/badge.svg)](https://github.com/nightcinder/wmr-companion/actions/workflows/security.yml)
[![codeql](https://github.com/nightcinder/wmr-companion/actions/workflows/codeql.yml/badge.svg)](https://github.com/nightcinder/wmr-companion/actions/workflows/codeql.yml)

Flutter app and library for Windows Mixed Reality motion controllers. It connects to the [WMR_Bridge](https://github.com/nightcinder/WMR_Bridge) firmware on an ESP32 over BLE GATT. It also connects to the Linux and Raspberry Pi bridge daemon over a WebSocket on Wi-Fi. It fuses controller orientation on the phone in 3DoF with a Madgwick or Mahony filter. It shows a debug 3D view with link statistics and records raw captures. The end goal is gamepad-style 3DoF input.

The reference app runs on Android and iOS. Twelve Dart packages split the pipeline so other apps can reuse it. They are publish-ready but not on pub.dev. A native Swift framework, `WMRCompanionKit`, supports iOS 18 and later, macOS 12 and later, and visionOS 1 and later. A native visionOS app adds head and hand tracking.

## Release state

The current stable release is v0.3.26. It ships a signed unified Android APK, so one APK serves the VITURE and XREAL builds. The latest pre-release is v0.3.27-rc.5. The app pubspec on `main` sets `version: 0.3.27+35`. The Dart packages are at `0.3.0` and are not on pub.dev.

Hardware validation is incomplete. The VITURE and XREAL adapters have no run on a real headset. The Android XR adapter ran on a Google Aura headset for pose-filter captures. The capture screen and gamepad output have no reported run on a phone with a real bridge. Anything not marked "checked" in [docs/STATUS.md](docs/STATUS.md) has not run on hardware.

## What the app does

- Connect: scan for a `WMR Bridge` over BLE. Scan the LAN for a Raspberry Pi bridge. Or enter a Wi-Fi host, port and token. On BLE, the app requests an ATT MTU of 517 and high connection priority, then subscribes to one stream. On Wi-Fi, the bridge daemon serves the same streams over a WebSocket. The streams are mutually exclusive.
- Debug: per-hand 3D orientation, quaternion and Euler readout, packet rate, sequence gaps and missing reports. The panel also shows time-step statistics, gyro bias, axis-mapping toggles and an orientation reset. Yaw drifts without a magnetometer.
- Bench: a guided bench, plus 6DoF head-pose and hand views for the VITURE and XREAL adapters. A Unity export needs Unity 6000.0.27f1 and the vendor SDKs, so a maintainer makes that build.
- Capture: guided raw capture from FF11 in the same file format as the WMR_Bridge capture tool. You can share a capture from the phone. A diagnostic bundle carries a device environment snapshot.
- Latency: inter-arrival times, sequence gaps, tick-based loss and the FF15 echo round trip. Export is CSV and JSON.
- Gamepad: map both controllers to one gamepad. The settings are saved in the app documents directory. Output goes to an optional Bluetooth HID device or to the experimental DroidDeck `v0` 6DoF stream over a local socket.
- Updates: in-app self-updates for Android release builds, and update checks for the Raspberry Pi bridge.

A fake bridge drives the tests and the `example/` host without hardware.

## In-app updates

When a newer Android release exists, the Connect screen shows an update banner. You can also select **Check for updates** in the top menu and then **Update app** or **Install update**.

Android needs the one-time **Install unknown apps** permission before the first install. If the permission is missing, the update button opens Android Settings and changes to **Allow installs**. On a phone, turn on the permission in Android Settings and return to the app.

The VITURE Pro Neckband has no D-pad. Use the Volume buttons to move focus, hold Volume Down to select, and hold Volume Up to go back. You can also turn on headgaze with `Settings + Power` and point at the control. The Neckband Remote application also works.

The client downloads `SHA256SUMS` and the APK to temporary storage. It makes sure that the file digest matches the checksum file. Android then makes sure that the release signing certificate matches the installed application. The release key is shared across release builds, so updates install in place. A phone with a debug build from before 0.3.3 or a locally signed build must be uninstalled once first. A stalled check or download is aborted on its deadline (documents after 8 s; APK headers or body after 30 s of inactivity, capped at 15 min overall), and any partial file is deleted so the update can be retried. See [docs/RELEASE_SIGNING.md](docs/RELEASE_SIGNING.md).

## Bridge updates

The Connect screen checks for Raspberry Pi bridge updates and shows the firmware and package version of the connected bridge.

Select **Check for updates** beside the bridge version row to query GitHub Releases. The default check reads stable releases only. Select the **Include pre-release bridge builds** checkbox to include release candidates.

An in-app bridge upgrade needs a bridge daemon that advertises `upgradeCapable`. A pre-release upgrade also needs `upgradePreReleaseCapable`, a Wi-Fi connection and token authentication. If the bridge lacks a capability, the app shows a manual install command. See [docs/BRIDGE_UPDATES.md](docs/BRIDGE_UPDATES.md) for the commands and upgrade notes.

## Repo layout

| Path | Contents |
| --- | --- |
| `apps/wmr_companion_app/` | Flutter reference app |
| `apps/wmr_visionos_app/` | Native visionOS app built on `WMRCompanionKit` |
| `packages/` | Twelve Dart packages, the Swift `WMRCompanionKit` framework, and the C# Unity project `wmr_tracking_unity` |
| `example/` | Minimal Flutter host that uses the `WmrCompanion` facade |
| `docs/` | Status, plan, protocol, bridge updates, capture, latency, gamepad and tracking notes |
| `tool/`, `tools/` | Build, release and repository check scripts |
| `HANDOFF.md` | Rules, environment, current state and cleanup list |

## Build and test

Run `flutter pub get` from the repository root. It resolves the whole workspace:

```
flutter pub get
cd apps/wmr_companion_app
dart format --output=none --set-exit-if-changed lib test
flutter analyze
flutter test
```

Run the suite of each package you change. Pure Dart packages use `dart test` and Flutter packages use `flutter test`. The Swift targets use `swift test`:

```
(cd packages/WMRCompanionKit && swift test)
(cd apps/wmr_visionos_app && swift test)
```

The full package list and the other CI commands are in [HANDOFF.md](HANDOFF.md) and [.github/workflows/ci.yml](.github/workflows/ci.yml).

Build an Android APK from `apps/wmr_companion_app`:

```
tool/build_flavor.sh unified
```

The script builds a debug APK by default. Add `--release` for a release build. The output is `build/app/outputs/flutter-apk/app-unified-debug.apk`. The `base` flavor has no Unity runtime, and `unified` is the only flavor that ships. BLE needs a physical phone, because an emulator does not provide it.

Install the APK on a phone in the personal profile:

```
adb install --user 0 build/app/outputs/flutter-apk/app-unified-debug.apk
```

Run the example host, which uses a fake transport:

```
cd example
flutter test
flutter run
```

## Documentation

- [docs/STATUS.md](docs/STATUS.md): current state, hardware results and roadmap
- [docs/PLAN.md](docs/PLAN.md): architecture and milestones
- [docs/LIBRARY.md](docs/LIBRARY.md): package API and host integration
- [docs/PROTOCOL.md](docs/PROTOCOL.md): bridge protocol and app-side decisions
- [docs/TRACKING.md](docs/TRACKING.md): head and hand tracking design
- [docs/IOS.md](docs/IOS.md): Swift framework and visionOS setup
- [docs/GAMEPAD.md](docs/GAMEPAD.md), [docs/CAPTURE.md](docs/CAPTURE.md), [docs/LATENCY.md](docs/LATENCY.md): feature notes

## License

MIT, see [LICENSE](LICENSE). Third-party packages keep their own licenses. The firmware repository is under a separate license derived from BlueKitchen BTStack.
