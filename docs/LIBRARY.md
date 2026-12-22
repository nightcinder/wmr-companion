# Companion as a Flutter library

Status: **phases 1–4 and 7 have landed, and phase 8's packaging half is done.**
The repository is a Dart pub workspace with one lockfile and twelve packages at
`0.3.0`. All twelve are publishable: the dry-runs are clean, the export-boundary
tests pass, and CI runs a fresh-app check.

`packages/wmr_core` holds the pure-Dart protocol, domain, `BleTransport`
interface, controller service and pure services. `packages/wmr_companion` is the
public facade (`WmrCompanion`, config, models, typed errors) with an API README
and tests. `packages/wmr_ble` owns the `universal_ble` adapter and transport.
`packages/wmr_ws` provides the WebSocket transport for the Linux/Raspberry Pi
Wi-Fi bridge daemon. `packages/wmr_companion_ui` holds optional orientation,
link, stats and gamepad widgets. `packages/wmr_companion_hid_android` holds the
optional Android HID output. `packages/wmr_fusion` holds the Madgwick and Mahony
filters. `packages/wmr_tracking` provides the head/hand tracking seam and 6DoF
controller fusion. Its vendor adapters are `wmr_tracking_android_xr`,
`wmr_tracking_viture` and `wmr_tracking_xreal`, and `wmr_tracking_dispatch`
selects the vendor source for them. No vendor adapter has run on hardware (see
[TRACKING.md](TRACKING.md)).

The reference app depends on the packages through the workspace and drives its
real connection through `ControllerService`. `example/` is a minimal Flutter host
that uses the facade. `BleTransport` is GATT-shaped. Its name is settled for
`0.1.0` and later. The owner decided to keep it, so no rename is made.

**Release status (owner, 2026-10-23).** `0.3.0` is **not published**
to pub.dev. Publication is on hold. The iOS 18 device gate (phase 5) is
**waived for this release line**. This release ships without iOS hardware
evidence. That waives the gate, not the fact: **nothing here has been run on
iOS hardware**. The phase-6 native transport stays unstarted because its
measurements do not exist.

Related: [PLAN.md](PLAN.md) (current architecture), [STATUS.md](STATUS.md)
(current state), [GAMEPAD.md](GAMEPAD.md) (mapping and output options),
[PROTOCOL.md](PROTOCOL.md) (wire format, app-side decisions), and
[IOS.md](IOS.md) with the native `WMRCompanionKit` from PR #37.

## 1. Decision in one page

Turn the app into a **federated set of Flutter packages** whose public surface
is an in-process controller API, not an app and not a system-wide gamepad.

- **Android and iOS are both in scope from the first release.** This is a
  cross-platform Flutter library, not an Android app with an iOS follow-up. The
  first version must build and run on both; desktop and web are out of scope.
  Where the platforms differ (HID availability, MTU/interval control), the
  difference is documented and hidden behind the facade.
- **Core value is the pipeline, not the screens.** Scan, connect, FF11/FF12/FF14
  parsing, FF13 calibration, FF15 echo, loss/latency statistics, 3DoF fusion,
  gamepad mapping and multi-bridge coordination are reusable. The Connect,
  Debug, Capture, Latency and Gamepad screens are a reference/diagnostic app
  built on top.
- **On iOS, distribute behavior instead of pretending to be a gamepad.** iOS
  gives third-party apps no public way to register a system-wide virtual
  controller or a Bluetooth HID device. The workable answer is for the *host
  app* to link this library and consume `GamepadState`/`WmrControllerUpdate`
  inside its own process. That is the "bypass": no OS-level injection is
  needed, so the missing iOS HID API stops being a blocker. Android can keep
  the existing Bluetooth HID output as an **optional Android-only plugin
  package** for hosts that want the phone to appear as a system HID gamepad
  (for example to a PC or console); it is still a Flutter plugin, so its
  consumers are Flutter apps on Android, and it is no longer the primary
  delivery mechanism.
- **One Dart pipeline, platform-specific transports.** Keep protocol parsing and
  fusion in Dart so there is one implementation and one set of golden tests.
  Put the platform difference behind the existing `BleTransport` seam:
  `universal_ble` first on Android and iOS, a native CoreBluetooth transport
  (reusing the transport half of `WMRCompanionKit`) when iOS latency,
  background behavior or MTU visibility demand it.
- **Ship in phases, never a big-bang rewrite.** Extract pure Dart first, keep
  the app compiling through path dependencies, then extract Flutter/BLE, then
  the UI kit. Each phase is a small PR with the app as its first consumer.

## 2. Why a library, and what "bypassing iOS" means

Today the app is the only way to use the pipeline. Anyone who wants WMR
controller input in a game, emulator, XR shell or prototype must either use the
whole app (Android, system HID) or reimplement the protocol. A library changes
that:

| Consumer | Today | With the library |
| --- | --- | --- |
| Flutter game/app on Android | Use the app's HID output, if the vendor enables the profile | Import the package, read `GamepadState`/orientation directly |
| Flutter app on iOS | Not possible: no virtual gamepad/HID API | Import the package, read state in-process |
| Unity/Unreal/native app | Reimplement FF10–FF15 | Out of scope for v1; native kits (iOS `WMRCompanionKit`, Android probe) are the seam later |
| Diagnostics/QA | The companion app | Same app, rebuilt on the packages |

The iOS constraint, stated precisely:

- iOS has no public API equivalent to Android's `BluetoothHidDevice`. A normal
  app cannot make the phone appear as a Bluetooth HID gamepad to a PC or console.
- `GameController`/`GCController` is for *reading* controllers the system
  already knows about, not for publishing a virtual one.
- System-wide input injection is not available to App Store apps.
- Therefore the only general iOS path is **in-app consumption**: the app that
  wants the input embeds the pipeline. A Flutter library is exactly that, and
  it also removes the phone-as-middleman HID link from the latency budget.

The library therefore targets **Android and iOS together**: iOS is a first-class
platform from v1, not a later port. Android keeps a better system-wide story
(HID output, optional package) but that is an add-on, not the core promise.

This is an architectural bypass, not a platform or security bypass. It also
means the target audience is Flutter apps (games, emulators, XR/visionOS
shells, prototypes), not arbitrary iOS apps or consoles. For a system-wide
gamepad on iOS the only remaining route is firmware/hardware (the parked
"ESP32 as HID gamepad" idea, `GAMEPAD.md` option D), which is outside this
framework.

## 3. What is reusable today

Inventory as it stood before phase 1 (imports checked; see
`grep '^import .package:' lib`). Protocol, domain, `BleTransport`, the controller
service and the pure services have since moved to `packages/wmr_core/`; the
paths below are the original ones, quoted in the rest of the document where the
plan was written:

| Layer | Files | Dependencies | Reuse |
| --- | --- | --- | --- |
| Protocol | `lib/protocol/` (GATT ids, FF11 fragments, FF12/FF14 records and batches, FF13 block, Switch calibration and burst timing, FF15 echo, bridge status) | pure Dart | **Direct.** Golden-vector tests already exist |
| Domain | `lib/domain/` (tick timing, gyro bias, axis mapping, hand pipeline, orientation, stick centre, gamepad mapping) | pure Dart + `vector_math` | **Direct.** `gamepad.dart` is already stateless |
| Fusion | `packages/wmr_fusion/` | pure Dart, own vector/quaternion types | **Direct.** Optional; see math-type note in §9 |
| Service | `lib/services/controller_service.dart` | `dart:async` + domain/protocol | **Direct**, after a small transport-injection pass |
| File services | capture/latency/settings stores | `dart:io`, injectable directories; `config_key_store` uses Flutter assets | Move file IO behind injected `Directory`/asset loader |
| BLE | `lib/ble/ble_transport.dart`, `universal_ble_*`, fakes | Flutter plugin (`universal_ble`) | **Seam stays**; implementation becomes a package |
| HID | `lib/hid/` | Flutter services, Riverpod, Kotlin plugin | **Optional add-on**, not core |
| UI | `lib/ui/` | Flutter + Riverpod | **Optional UI package**; never required by consumers |
| App shell | `lib/main.dart`, `lib/app.dart` | Flutter | Becomes the example/reference app |

The important property already present: `BleTransport` is an interface, the
protocol is pure Dart, and the fake transport/bridge drive tests without
hardware. The extraction is mostly movement and dependency injection, not a
rewrite.

## 4. Target package topology

```
apps/wmr_companion_app                  reference app: Connect (BLE & Wi-Fi), Debug,
  |                                     Capture, Latency, Gamepad; hardware QA target
  +-- wmr_companion_ui (optional)       reusable widgets (3D view, link panel)
  +-- wmr_companion                     umbrella Flutter package, public API
  |     +-- wmr_core                    pure Dart: protocol + domain + services
  |     |     +-- wmr_fusion            pure Dart: Madgwick/Mahony
  |     +-- wmr_tracking                pure Dart: head/hand tracking seam, 6DoF fusion
  |     |     +-- wmr_tracking_dispatch Flutter plugin: vendor detection and UnityPlayer dispatch
  |     +-- wmr_tracking_android_xr     optional: Android XR Kotlin tracking plugin
  |     +-- wmr_tracking_viture         optional: VITURE Pro Neckband Unity UaaL relay plugin (uses dispatch)
  |     +-- wmr_tracking_xreal          optional: XREAL Air 2 Ultra Unity UaaL relay plugin (uses dispatch)
  |     +-- wmr_ble                     Flutter plugin: universal_ble + native
  |     +-- wmr_ws                      pure Dart: WebSocket transport (Linux/Pi Wi-Fi daemon)
  +-- wmr_companion_hid_android         optional: phone-as-HID-gamepad output
```

| Package | Kind | Publishes | Responsibility | Must not import |
| --- | --- | --- | --- | --- |
| `wmr_core` | Dart | yes (after API freeze) | GATT ids, parsers, reassembler, config decode, echo, hand pipeline, loss/latency maths, gamepad mapping, `BleTransport` interface, `ControllerService` | Flutter, Riverpod, plugins, `dart:ui` |
| `wmr_fusion` | Dart | yes | 3DoF filters only | any package (zero dependencies) |
| `wmr_tracking` | Dart | yes (on hold) | `TrackingSource` seam, normalised head/hand frames, clock alignment, 6DoF controller fusion, vendor profiles | any plugin, Flutter, BLE, the facade |
| `wmr_tracking_dispatch` | Flutter plugin | yes | Vendor detection and single-owner `UnityPlayer` dispatch for the VITURE and XREAL tracking plugins | Core internals, the facade |
| `wmr_ble` | Flutter plugin | yes | `UniversalBleTransport`, native iOS/Android transports, permissions, adapter-state and app-lifecycle handling | UI, Riverpod, app settings |
| `wmr_ws` | Dart | yes | `WmrWsTransport`: WebSocket transport for Linux/Pi Wi-Fi daemon behind `BleTransport` seam | Flutter, Riverpod, plugins, `dart:ui` |
| `wmr_companion` | Dart (Flutter once the BLE plugin lands) | yes | Facade (`WmrCompanion`), models/DTOs, defaults, lifecycle, capture/latency recorders with injected sinks | UI widgets, Riverpod |
| `wmr_companion_ui` | Flutter | optional | Debug 3D view, stats panel, gamepad tester | Core internals; talks to the facade |
| `wmr_companion_hid_android` | Flutter plugin | optional | Existing `BluetoothHidDevice` output | Core internals |
| `wmr_tracking_android_xr` | Flutter plugin | optional | Android XR head + 26-joint hand `TrackingSource` (default off) | Core internals, the facade |
| `wmr_tracking_viture` | Flutter plugin | optional | VITURE Pro Neckband Unity UaaL head + 26-joint hand `TrackingSource` (default off) | Core internals, the facade |
| `wmr_tracking_xreal` | Flutter plugin | optional | XREAL Air 2 Ultra Unity UaaL head + 26-joint hand `TrackingSource` (default off) | Core internals, the facade |
| `apps/wmr_companion_app` | Flutter app | no | The current app; uses `ControllerService` and the optional UI and HID packages directly | n/a |

Use a Dart pub workspace (SDK is already `^3.13.5`) rather than adding Melos.
Internal dependencies are hosted constraints (`wmr_core: ^0.3.0`) resolved to
the local members by the workspace; no `path:` dependencies remain. Keep
the package names unpretentious and stable: `wmr_core`, `wmr_ble`,
`wmr_companion`, `wmr_companion_ui`, `wmr_companion_hid_android`.

Why not a single package with everything? Because a consumer that only wants
protocol/fusion must not inherit a BLE plugin, file plugins and Riverpod, and
because the pure-Dart core is the part most worth testing on the host without a
device. The split also keeps `wmr_companion_ui` optional, which matters for app
size and for non-Flutter-rendered consumers.

## 5. Public API

The facade is the only required import. It is deliberately **not** Riverpod:
Riverpod is an app-state choice, so the library exposes `Stream`s,
`ValueListenable`s and plain immutable models that any state layer can adapt.
No singletons (unlike the native kit's `WMRCompanionClient.shared`) so tests
and two independent sessions in one process stay possible.

```dart
import 'package:wmr_companion/wmr_companion.dart';

final wmr = WmrCompanion(
  ble: transport,                            // any BleTransport
  config: WmrCompanionConfig(
    streamMode: StreamMode.batched,          // FF14
    fusion: FusionConfig.madgwick(beta: 0.05)));

await wmr.initialize();                      // adapter state, permissions (wmr_ble)
await wmr.startScan();
await for (final devices in wmr.bridges) {   // Stream<List<WmrBridgeDevice>>
  WmrBridgeDevice? bridge;
  for (final device in devices) {
    if (device.name == 'WMR Bridge') {
      bridge = device;
      break;
    }
  }
  if (bridge == null) continue;
  await wmr.connect(bridge);
  break;
}
await wmr.setStreamMode(StreamMode.batched); // FF14

// One stream per concern; all hot paths are broadcast.
final subs = [
  wmr.controllers.listen((WmrControllerUpdate u) {
    // u.hand, u.receivedAtUs, u.frame (FF11), u.decoded (FF12/FF14),
    // u.orientation (quaternion), u.input, u.stats
  }),
  wmr.gamepad.listen((GamepadState s) {
    // Buttons, sticks, triggers, optional tilt; ready to drive a game.
  }),
  wmr.link.listen((WmrLinkSnapshot s) {
    // MTU, RSSI, rate, gaps, tick-loss.
  }),
];

await wmr.dispose();
```

The example above is the one in `packages/wmr_companion/README.md`, and
`packages/wmr_companion/test/readme_example_test.dart` runs it against the fake
bridge.

Supporting shapes as frozen in phase 2:

```dart
enum Hand { left, right }
enum WmrConnectionState { idle, scanning, connecting, ready, reconnecting, failed }

class WmrBridgeDevice { final String id; final String? name; final int? rssi; }

class WmrControllerUpdate {
  final Hand hand;
  final int receivedAtUs;          // monotonic, stamped at transport boundary
  final WmrFrame? frame;           // raw FF11
  final DecodedRecord? decoded;    // FF12/FF14
  final Quaternion? orientation;   // fused, null until seeded
  final HandInput? input;          // buttons, stick, trackpad, trigger; null on FF11
  final WmrHandStats stats;        // rate, gaps, tick loss, dt
}

class WmrCompanionConfig {
  final StreamMode streamMode;     // none | raw | decoded | batched
  final FusionConfig fusion;       // filter kind + gains
  final AxisMapping axisMapping;
  final GamepadConfig gamepad;
  final StickConfig sticks;
  final bool autoReconnect;        // retry after an unexpected drop
  final List<Duration> reconnectBackoff; // one attempt per entry
}
```

The `0.3.0` facade also wraps the control characteristics outside the stream set:

- `controllerStatus`, `readControllerStatus()` and `sendControllerCommand()` for FF17.
- `readConfig(Hand)` for the FF13 configuration block, with CRC-32 checking.
- `ping()` for one FF15 echo round trip.

Reconnect uses `WmrCompanionConfig.reconnectBackoff`. Its default is
`[500 ms, 1 s, 2 s, 4 s, 8 s]`, with one attempt per entry.

`requestedMtu` and `requestHighPriority` are deliberately **not** in the
phase-2 config: `BleTransport` has no request call, and a config field that
does nothing is a lie. `wmr_ble` requests MTU 517 and high priority on
every connect; exposing them through the facade is a later API decision.

API rules:

- **Lifecycle is explicit.** `initialize` → `startScan`/`connect` →
  `setStreamMode` → `dispose`. No work starts in a constructor. Reconnect is a
  first-class state, not an exception.
- **Errors are typed and terminal/non-terminal is visible.** E.g.
  `WmrConnectionException`, `WmrStreamModeException` (ATT 0x80, MTU too small),
  `WmrTransportException`, `WmrConfigException` (CRC, missing Monado key). No
  raw platform exceptions leak.
- **Timestamps at the boundary.** The transport stamps arrival with a monotonic
  clock before any parsing, as `PLAN.md` requires. For FF12/FF14, `dt` still
  comes from device ticks, never the phone clock.
- **No hidden globals or static state.** Two bridges/sessions in one process
  must work; multi-bridge is already a product direction (PR #34).
- **Inputs are injectable.** `BleTransport`, fusion filter, `AxisMapping`,
  `GamepadConfig`, clock and file sink are constructor/config arguments.
- **Optional features fail soft.** Capture/latency recorders are not started
  unless asked; a missing Monado key is a status, not an exception; HID output
  is a separate package that can report `unsupported`.
- **Public surface is tested.** A small API test compiles the README example
  and refuses accidental exports from `lib/src/`.

## 6. Platform strategy: one seam, two transports

**Android and iOS are both v1 targets.** The transport sequence below is about
implementation order inside v1, not platform scope: both platforms ship in the
first public version.

```
WmrCompanion
  -> ControllerService -> parsers + fusion + gamepad mapping   (Dart, shared)
  -> BleTransport                                              (interface, GATT-shaped)
       +-- UniversalBleTransport   Android + iOS, BLE phase 1
       +-- WmrWsTransport          Linux / Raspberry Pi Wi-Fi WebSocket (host-tested)
       +-- NativeIosTransport      CoreBluetooth via WMRCompanionKit, phase 2
       +-- NativeAndroidTransport  optional, if the M7 baseline demands it
       +-- FakeTransport           tests, replay, UI development
```

`BleTransport` already has the right shape: scan, connect, discover,
subscribe → `Stream<Uint8List>` with arrival timestamp, write, disconnect, plus
MTU/RSSI/connection info. The native transports and `WmrWsTransport` implement the same interface;
nothing above knows which one is in use. Note that `BleTransport` is GATT-shaped, but its
name is settled for `0.1.0` (owner decision); no rename.

**Phase 1 (lowest risk): `universal_ble` on both platforms.** The Dart pipeline
already runs on Android at ~200 Hz per hand. On iOS, `universal_ble` uses
CoreBluetooth; the open questions are latency and jitter, MTU visibility, and
background behavior. This is the cheapest way to get a real iOS library build
and measure it.

**Phase 2 (when measurements justify it): native iOS transport.** (PR
#37) already built `packages/WMRCompanionKit`: CoreBluetooth central,
FF11–FF17 parsing, fusion, multi-bridge and a Combine/async facade, with a
SwiftUI probe. `WMRCompanionClient` publishes `firmwareVersionPublisher` and
`controllerStatusPublisher`, and exposes `readControllerStatus()` and
`sendControllerCommand(_:hand:)`. For the Flutter library, reuse its **transport**
and, if needed, its native pipeline behind a platform channel or FFI. Two viable shapes:

| Shape | Native side does | Dart side does | Trade-off |
| --- | --- | --- | --- |
| A. Native transport only | Scan/connect/MTU/RSSI, emits `(bytes, uptimeNs)` | Parsing, fusion, mapping, public API | One protocol implementation; best for consistency; channel overhead per notification (~200/s/hand) must be measured |
| B. Native pipeline | Full pipeline, emits decoded states | Thin typed bridge + facade | Lowest iOS latency and works in background; duplicates protocol/fusion logic already in Swift; parity risk |

Recommendation: **A first**, because the public contract is then identical on
both platforms and golden vectors stay in one language. Keep B as the escape
hatch if channel overhead or background execution becomes the limiting factor.
Either way, do not create a third protocol implementation: the Swift kit is the
iOS reference, Dart is the library reference, and both consume the same golden
fixtures.

Platform notes to encode in the package docs:

- **Android:** `BLUETOOTH_SCAN` (`neverForLocation`) and `BLUETOOTH_CONNECT`;
  legacy `ACCESS_FINE_LOCATION` with `maxSdkVersion=30`. Request MTU 517 and
  high connection priority after every connect (best effort; Android 14+ can
  ignore MTU). The plugin merges permissions; the host app still describes why.
- **iOS:** `NSBluetoothAlwaysUsageDescription` (and the older peripheral key if
  the host targets it), `bluetooth-central` background mode if background
  operation is claimed. iOS picks MTU and connection interval; do not promise
  either. `universal_ble` needs the host's `Info.plist` entries; the package
  cannot add them.
- **visionOS:** the same CoreBluetooth path as iOS where the OS permits it; the
  in-process API is the natural fit for XR shells that already render their own
  content. Treat it as supported-by-construction, verified later.
- **Desktop/web:** out of scope for v1. `BleTransport` leaves room, but no
  claim is made.

## 7. Data flow after extraction

```
host app
  |  imports package:wmr_companion
  v
WmrCompanion facade
  |  config, lifecycle, public streams
  v
ControllerService  --(per hand)-->  HandPipeline
  |                                   | tick timing, gyro bias,
  |                                   | axis mapping, fusion, stick centre
  |                                   v
  |                                WmrControllerUpdate / GamepadState
  v
BleTransport (wmr_ble)
  |  universal_ble or CoreBluetooth/GATT
  v
WMR Bridge (ESP32)  -- BLE FF10/FF11..FF15 -->  WMR controllers
```

The app-only concerns (screens, Riverpod providers, file pickers, share
sheets, HID output, debug painters) sit above or beside this line and are not
imported by `wmr_core` or `wmr_companion`.

## 8. Repository layout after extraction

```
wmr-companion/
  apps/wmr_companion_app/        # reference app (moved here in M10.5)
  example/                       # phase 4: minimal host (one facade, gamepad stream) (landed)
  packages/
    wmr_core/                    # phase 1: pure Dart (landed)
    wmr_fusion/                  # existing, kept pure Dart (landed)
    wmr_tracking/                # head/hand tracking seam + 6DoF fusion
    wmr_ble/                     # phase 3: universal_ble transport, link status, lifecycle hook (landed)
    wmr_ws/                      # M14.1: WebSocket transport for Linux/Pi Wi-Fi daemon (landed)
    wmr_companion/               # phase 2: umbrella facade (landed)
    wmr_companion_ui/            # phase 7: optional widgets (landed)
    wmr_companion_hid_android/   # phase 7: optional Android HID output (landed)
    WMRCompanionKit/             # native Swift kit (PR #37)
  docs/                          # unchanged, plus this file
  tool/                          # capture/analysis, probes
```

The app lives in `apps/wmr_companion_app` (M10.5) and depends on the
packages through the workspace. Its pubspec package name is already
`wmr_companion_app` (phase 2) so the facade can own the `wmr_companion` name;
the directory move changed paths, not imports.

## 9. Compatibility, publishing and licensing

- **Semantic versioning** per package. `wmr_core` and `wmr_fusion` can reach
  1.0 first; `wmr_companion` follows once the facade is stable.
- **Protocol compatibility and firmware matrix:** The canonical compatibility
  matrix between `WMR_Bridge` firmware and the `wmr-companion` packages is
  published in `WMR_Bridge` at [`docs/COMPATIBILITY.md`](https://github.com/nightcinder/WMR_Bridge/blob/main/docs/COMPATIBILITY.md).
  That document is the **canonical copy** to avoid drift between the two repos.
  It is keyed on the bridge's read-only GATT characteristic `FF16` (`PROJECT_VER`,
  max 31 bytes UTF-8) and covers all three firmware eras:
  1. *Older than #38 (`41771f8`):* No FF16 characteristic. The facade leaves
     `snapshot.protocol.firmwareVersion` as null and `features.firmwareVersion` as
     false; FF11/FF12 are available, FF14 depends on batching support & ATT MTU >= 61,
     and FF13/FF15 are optional per the canonical matrix.
  2. *Builds between #38 and `v0.1.0-rc1` (`547ab09`):* FF16 reports a git commit
     placeholder (`0.0.0+<sha>`).
  3. *`v0.1.0-rc1` (`547ab09`) and later:* First build whose FF16 reports a real
     version (`0.1.0-rc1`).
  4. *Linux / Raspberry Pi Wi-Fi host bridge (`wmr_ws`, M14):* Connects over WebSocket
     (`ws://<host>:8765/wmr`). Handshake `hello` returns daemon `version` (synthesized as
     FF16), `protocol: 1`, and `streams: ["raw", "decoded", "batched"]` (synthesized as FF10
     GATT services FF11, FF12, FF14, FF15, FF16; no FF13 config block). Wi-Fi link is
     host-tested/loopback-only until the Pi hardware sitting (P6).
  All twelve packages at `0.3.0` in source speak to every era. Two critical statuses
  must be stated, not implied:
  - **The library is not published:** All twelve packages are at `0.3.0` in source/git
    only; publication to pub.dev is on hold by owner decision (2026-10-23;
    see [PUBLISHING.md](PUBLISHING.md) §5). Nothing is available on pub.dev.
  - **The firmware release is a prerelease:** `v0.1.0-rc1` is flagged prerelease
    and is not "Latest"; it is hardware-unverified (CI-compiled only; no board has
    been flashed or confirmed by CI).
  Unknown fields or characteristics are ignored, so a newer bridge does not crash
  an older client.
- **Publish on pub.dev** after the API freeze. The twelve packages no longer carry
  `publish_to: none` and their dry-runs are clean (#49/#54/#61). The actual `0.3.0`
  upload is on hold by owner decision (2026-10-23), see [PUBLISHING.md](PUBLISHING.md) §5.
  Keep the app's and `example/`'s `publish_to: none`.
- **License:** MIT for the Dart packages and app. The Monado XOR key table is
  fetched, never committed (`HANDOFF.md` §3); the library accepts key bytes
  from the host and documents the BSL-1.0 notice. Do not bundle the key in a
  published package.
- **Firmware license is separate:** `WMR_Bridge` is BTstack-derived and
  non-commercial. The library talks to it over BLE and does not redistribute
  firmware; say so in the README so consumers are not surprised.
- **Math types:** `lib/domain` uses `vector_math` while `wmr_fusion` has its own
  `Vector3`/`Quaternion`. Freeze one public math vocabulary in `wmr_core`
  (recommend `vector_math`'s `Quaternion`/`Vector3`), and keep the conversion at
  the fusion boundary. Do not leak two quaternion types to consumers.
- **Minimum platforms:** Android `minSdk` per `universal_ble`; iOS 18 is the
  floor, as decided by the owner. Revisit only if it blocks a specific
  target; a library with a high floor is an adoption tax.
- **No plugin leakage:** `path_provider`, `share_plus` and `permission_handler`
  stay in the app or in optional packages. Core services take a `Directory` or
  a sink; the facade does not require file plugins.

## 10. Migration plan

Each phase is a PR-sized change, reviewed with the app as the first consumer.
A phase is done only when `dart format`, `flutter analyze`, `flutter test`,
package tests and the debug APK are green, and no behavior changed unless the
phase says so.

| # | Phase | Work | Acceptance |
| --- | --- | --- | --- |
| 0 | Framework (this doc) | Record the decision, package map, API and phases | Owner agrees on package names, iOS approach and scope |
| 1 | Pure-Dart core | Move `protocol/`, `domain/`, `controller_service` and pure services into `packages/wmr_core`; app depends by path; move tests and golden fixtures | App and core tests green; `wmr_core` has no Flutter/Riverpod import (CI grep) |
| 2 | Public facade | Add `WmrCompanion`, config, models, typed errors, `FakeTransport` example, API README; app uses the facade through a thin adapter | App works unchanged; README example compiles as a test; no `package:flutter` in `wmr_companion`'s public exports except the plugin type (met: the phase-2 facade has no Flutter dependency at all) |
| 3 | BLE package | Move `lib/ble/` into `wmr_ble`; keep `UniversalBleTransport` and fakes; add permission/adapter-state docs; inject app lifecycle | Android debug APK connects and streams on hardware (user-reported); fake tests green |
| 4 | Reference app | Move the current app to `apps/wmr_companion_app` (M10.5); move UI/Riverpod/HID there; add an `example/` mini-app showing 20 lines to gamepad state | CI builds app; example builds; no UI code in core/facade |
| 5 | iOS in v1 | Ship iOS in the same first release: add iOS to the BLE package, `Info.plist`/Podfile docs, macOS CI compile; measure `universal_ble` latency with the existing probe/decision rule; decide native transport **- device gate waived for this release line (owner, 2026-10-23); config/compile checks are in CI, no device run, no latency decision** | iOS example builds and connects on a device (user-reported); Android and iOS both pass the example app; latency decision recorded in `LATENCY.md` |
| 6 | Native iOS transport (conditional) | Platform channel to `WMRCompanionKit`'s transport; same `BleTransport` contract; parity tests on shared fixtures **- not started: its trigger (phase-5 measurements) does not exist** | iOS latency/background requirement met or explicitly declined with numbers |
| 7 | Optional packages | `wmr_companion_ui` (3D view/stats) and `wmr_companion_hid_android` (existing HID output) **landed** | App consumes the UI kit; HID package tested as before; neither is required by the facade |
| 8 | Publish | API freeze, docs, CHANGELOG, pub.dev, deprecation policy, example gallery **- packaging half landed (clean dry-runs, fresh-app check); the actual `pub publish` is on hold (owner, 2026-10-23)** | `dart pub publish --dry-run` clean; a fresh app can add the package and read gamepad state |

Phase 1 landed in #39 (`packages/wmr_core`), phase 2 in the facade PR
(`packages/wmr_companion`), phase 3 in #42, phase 4 in #43, phase 7 in #45/#48
and the publishable/packaging half of phase 8 in #49/#54.

Sequencing notes:

- Phases 1–5 are v1. Phase 6 is a transport upgrade, not the iOS launch: if
  measurements say `universal_ble` is good enough, iOS still ships in v1 and
  phase 6 never runs.
- Phase 1 must not change behavior. Do not "fix" the protocol while moving it.
- Phase 2 is where the API becomes a contract; freeze names and error types
  before phase 3.
- Phase 4 can be deferred if moving the app is disruptive; the root app can
  keep depending on path packages for several PRs.
- Phase 5 is the first real iOS evidence. **Its device gate was waived for this
  release line by the owner (2026-10-23), so iOS is shipped as designed and
  CI-compiled but not hardware-verified.** Until a device run happens, iOS is
  design-only and must be labelled as such; a later release that claims iOS
  support needs that run (and the latency decision) first.

## 11. Testing and CI

- **Golden vectors** for FF11/FF12/FF14/FF13/FF15 already exist; keep them as
  the cross-language contract. Add the same fixtures as JSON so Dart and Swift
  tests read identical bytes.
- **Pure-Dart tests** run with `dart test` in `wmr_core`/`wmr_fusion` (no
  emulator). `FakeTransport` replays recorded captures, so the facade is
  testable without a phone.
- **Boundary checks in CI:** fail if `wmr_core` imports Flutter, Riverpod or a
  plugin; fail if `wmr_companion` exports `lib/src/`; fail if a public API
  symbol is removed without a major version bump (optional, later).
- **Platform CI:** Linux format/analyze/test for packages and app; Android
  debug APK; macOS `swift test` for `WMRCompanionKit` and
  `flutter build ios --config-only --no-codesign` (already added).
- **Hardware checks stay with the owner.** The library README must say what was
  and was not run on hardware, and keep the existing "user-reported" rule.
- **Latency decision rule:** reuse `docs/LATENCY.md` / the M7.2 run sheet to
  decide Flutter vs native transport; do not switch on vibes.

## 12. Risks and mitigations

| Risk | Why it matters | Mitigation |
| --- | --- | --- |
| iOS `universal_ble` latency/jitter or background limits | Could make the Dart pipeline unusable for real-time input | Measure early (phase 5); keep native transport seam; fall back to native pipeline only if numbers demand |
| Two implementations drift (Dart + Swift kit) | Different bytes, different bugs on the two platforms | One golden-fixture corpus; protocol version; native transport-only shape A preferred |
| API churn before adoption | A published package is a promise | Freeze facade in phase 2; semver; `publish_to: none` until 1.0 |
| Plugin leakage (file/share/permission plugins) | Consumers inherit permissions and platform code they do not want | Injected sinks; optional packages; CI import boundary |
| Riverpod/UI coupling | Library unusable outside this app | Facade exposes streams/models; UI package optional |
| Hidden singleton/state | Two sessions, tests and multi-bridge break | Constructor injection; no static mutable state |
| Monado key licensing | Cannot redistribute the table | Host supplies key; docs and notice; never commit |
| Firmware license surprise | BTstack non-commercial terms | Separate firmware repo; README states the library does not include firmware |
| Scope creep into system-wide gamepad | Reopens the iOS dead end | State the boundary: in-process input; HID only optional on Android; hardware path separate |
| Loss/latency remains unsolved upstream | A clean API over a lossy link still disappoints | Keep link stats in the public surface; do not market it as lossless |

## 13. Open decisions for the owner

1. **Package names and publishing:** are `wmr_core`, `wmr_ble`,
   `wmr_companion` (and optional `wmr_companion_ui`,
   `wmr_companion_hid_android`) the names to freeze, and is publishing to
   pub.dev intended, or private/path-only for now? : **settled: `wmr_fusion`,
   `wmr_core`, `wmr_ble`, `wmr_companion`, `wmr_companion_ui` and
   `wmr_companion_hid_android`, and pub.dev is the target; `0.1.0` (now `0.3.0`) is held.**
2. **iOS phase 1 transport:** accept `universal_ble` first and measure, or go
   straight to the `WMRCompanionKit` transport on iOS? : **settled that
   `universal_ble` is the v1 transport on both platforms. It is still
   unmeasured on iOS because the device run was waived, so "measure" remains
   open for any later release.**
3. **App placement:** move the app to `apps/` (cleaner boundary) or keep it at
   the repo root during extraction (less churn)? : **settled: moved to
   `apps/wmr_companion_app` in M10.5.**
4. **Android HID:** keep the HID output as a supported optional package, or
   park it once the in-process API exists? : **settled: kept as the optional
   `wmr_companion_hid_android` package (phase 7).**
5. **Audience:** is the first consumer a Flutter game/emulator/XR app, or do we
   also need a non-Flutter SDK (then the native kits become products too)?

Settled: **iOS 18 is the minimum** (owner). **Android and iOS are both
in v1 scope** (owner, 2026-10-23). **Publication to pub.dev is the
release target and `0.1.0` (now `0.3.0`) is held for now** (owner, 2026-10-23). **The iOS 18 device gate is waived for this release line** (owner, 2026-10-23).

## 14. What this framework does not claim

- Phases 1–4, 7 and the packaging half of phase 8 are implemented. The iOS
  device run (phase 5) was waived for this release rather than passed, and
  `0.3.0` is not published.
- It is not an iOS virtual gamepad and cannot make one appear.
- It does not promise iOS background operation, MTU, or connection interval.
- It does not fix the upstream controller-to-ESP32 report loss
  (WMR_Bridge issue #18); it exposes the statistics needed to see it.
- Nothing here has been run on iOS hardware. 's Swift kit is unit-tested
  and CI-compiled; hardware behavior is still unverified.

## 15. Pi TCP/BLE fallback and discovery

The Pi daemon speaks the same FF11, FF12 and FF14 payloads over a WebSocket.
A host app can use it instead of, or beside, BLE GATT. The `wmr_ws` package
provides `WmrWsTransport`. The `CompositeBleTransport` in `wmr_companion`
prefers TCP and falls back to BLE without closing the logical connection.

### Discovery

`WmrWsDiscovery` runs two paths in parallel for one second:

1. A UDP probe to port 8765. The probe is `WMR_DISCOVER_V1 <nonce>`. The
   daemon replies by unicast with JSON metadata. The reply echoes the nonce
   and carries a stable `bridge_id`. It never carries the token.
2. A DNS-SD query for `_wmr-bridge._tcp.local`. The query goes to the mDNS
   group from an ephemeral port with the QU bit set. The caller never binds
   port 5353, so Android needs no `MulticastLock`.

Both replies are hints. `WmrWsTransport.connect()` checks that the WebSocket
`hello` reports the same `bridge_id` to bind the challenge transcript to the
intended device, authenticates both ends with HMAC-SHA256 challenge-response
(`version: 2`) when offered, and refuses silent downgrade to the legacy
plaintext token on non-loopback `ws://` without explicit one-shot user consent
(host-tested only).

### Fallback state machine

`CompositeBleTransport` connects in this order:

1. Try TCP endpoints that are known from configuration or discovery. The
   probe is skipped when no LAN interface is up, and it is capped at three
   seconds in total (`tcpProbeBudget`) with one candidate holding at most
   250 ms of it (`tcpCandidateShareCap`) — the last candidate alone keeps
   the whole remaining budget, so a slow but answering handshake still
   lands — because the BLE leg is always available; a phone with Wi-Fi off
   reaches BLE at once.
2. If TCP fails, connect over BLE GATT.
3. While on BLE, retry TCP every 2 seconds by default. For 30 seconds
   after a failover (`upgradeRetryWindow`) a failed retry redials within
   100 ms (`upgradeRetryDelay`) instead of waiting a whole tick, so a LAN
   link that is coming back is reached at most 400 ms after it answers —
   the 300 ms probe plus the re-arm — with no Pi-reachability check in
   between. One upgrade dial runs at most 300 ms
   (`upgradeProbeBudget`), so a failed pass ends fast instead of holding
   the leg for the whole probe budget.
4. When TCP connects, move the notification subscriptions to TCP without
   closing them.
5. If TCP drops later, fall back to BLE again.

The bridge is identified by `bridge_id` once a `hello` or an FF16 endpoint
document supplies it. Two scan results that resolve to the same id are
published once.

BLE notifications are gated per central by CCCD state. The composite turns its
own BLE notifications off when TCP becomes active. It writes 0x0000 only to the
characteristics it enabled. It does not ask the bridge to silence other
clients.

BLE notifications are re-stamped onto the TCP transport's clock as the
composite receives them. A failover does not move the timeline seen by
`ControllerService`.

### Episode outcomes and the bench receipt

Each link episode records how its failover and its latest dial ended. The
episode serializer writes the fields in
`packages/wmr_companion/lib/src/link_timeline.dart:126-146`. The diagnostics
bundle carries them under `link_timeline`
(`apps/wmr_companion_app/lib/services/test_bundle.dart:605`). The line
citations below resolve in `packages/wmr_companion/lib/src/link_timeline.dart`
unless another path is given.

| Field | Values | Meaning |
| --- | --- | --- |
| `failover_outcome` | `landed`, `lost` | How the failover to BLE ended (`:102-107`). |
| `failover_reason` | `no_candidate`, `connect_threw`, `activation_threw` | Why the last BLE candidate failed, when the outcome is `lost`. |
| `failover_candidate_count` | integer | BLE candidates the failover tried. |
| `upgrade_outcome` | `landed`, `no_candidate`, `dial_skipped`, `connect_threw`, `activation_threw`, `route_moved` | How the latest dial ended (`:109-113`). |
| `upgrade_candidate_count` | integer | TCP candidates in that dial. |
| `first_tcp_record_session` | string | TCP session that delivered the first TCP record (`:96-100`). |
| `first_tcp_record_wall_us` | integer | Phone wall clock at that record. |
| `recovery_lane` | `redial` | Lane that closed a failover with no landing (`:115-121`). |
| `recovery_us` | integer | When that recovery happened. |

The failover acquires a candidate before it declares loss. It uses the last
known bridge or waits for an in-flight scan
(`packages/wmr_companion/lib/src/composite_transport.dart:1107-1123`). It skips
a refused candidate and tries the next one (`:1126-1144`).

Both dial sites write the same fields. The upgrade probe
(`packages/wmr_companion/lib/src/composite_transport.dart:1248-1319`) and the
BLE-drop recovery (`:1177-1219`) call the same start, end, and outcome
methods, so one dial counts once.

A recovery is not a landing. When the app redial delivers TCP after a failover
that never landed, the episode records `recovery_lane: redial` and
`recovery_us`. It leaves the attempt count and the dial marks unchanged
(`packages/wmr_companion/lib/src/link_timeline.dart:115-121`,
`packages/wmr_companion/lib/src/composite_transport.dart:395-402`). A recovery
never satisfies the landing gate.

The landing gate is the first TCP record minus the dial start, both on the
phone clock, at most 750 ms
(`packages/wmr_companion/lib/src/link_timeline.dart:81-94`). A run without a
landing has no `first_tcp_record_us`. Its landing is unavailable, and the
bench records a failure row with the episode path.

In debug builds the app writes one line per receipt under Android tag
`WmrBenchReceipt`
(`apps/wmr_companion_app/lib/services/bench_receipt_log.dart:17`). The line is
`session=<session> first_tcp_record_us=<us> first_tcp_record_wall_us=<wall>`
(`:38-40`). The bench reads it with
`adb logcat -v raw -s WmrBenchReceipt:I` (`:4-6`). Release builds emit
nothing (`:9-10`,
`apps/wmr_companion_app/android/app/src/main/kotlin/com/onyxlens/wmr_companion/MainActivity.kt:48-55`).

### Library initialization snippet

```dart
import 'package:wmr_companion/wmr_companion.dart';
import 'package:wmr_ble/wmr_ble.dart';
import 'package:wmr_ws/wmr_ws.dart';

final tcp = WmrWsTransport(endpoints: const [], enableDiscovery: true);
final ble = UniversalBleTransport(adapter: UniversalBleAdapter());
final transport = CompositeBleTransport(tcp: tcp, ble: ble);

final wmr = WmrCompanion(ble: transport);
await wmr.initialize();
await wmr.startScan();
```

### Host permissions

Android host apps must declare these in `AndroidManifest.xml`:

- `android.permission.INTERNET`
- `android.permission.BLUETOOTH_SCAN` with `android:usesPermissionFlags="neverForLocation"`
- `android.permission.BLUETOOTH_CONNECT`

Android 11 (API 30) and older also need `ACCESS_FINE_LOCATION`,
`BLUETOOTH` and `BLUETOOTH_ADMIN` with `maxSdkVersion=30`. iOS host apps need `NSBluetoothAlwaysUsageDescription`
and, for background use, the `bluetooth-central` background mode. The
`universal_ble` package adds only `BLUETOOTH` and `BLUETOOTH_ADMIN` with
`maxSdkVersion=30`; the host app must declare the rest and explain why it
needs them.
