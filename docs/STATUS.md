# Project status

Last updated: 2026-12-07 for v0.3.26. v0.3.26 is the current full release and v0.3.25 is the previous one; the latest pre-release is v0.3.27-rc.5, published 2026-11-30. The 0.3.27 pre-releases carry the changes merged since v0.3.26 (#335, #338-#342). The BLE transport clears its sessions and reports `bluetoothOff` when the adapter goes off, then redials each dropped bridge when it returns (ONY-1557). A subscribed, connected BLE link that stays silent for 3 s is reported stalled, warn-only (ONY-1532). `wmr_core` adds a token-stamped UDP fallback for DroidDeck (ONY-1524), the app adds token entry and persistence for it (ONY-1525), and a device whose only non-loopback interfaces are cellular skips the LAN probe (ONY-1556). Later candidates add link-recovery recording and fixes, including a TCP-to-BLE takeover under 2.5 s (#379), and wire the raw IMU recorder into the app (#386). v0.3.26 makes the Wi-Fi transport detect a half-open TCP connection and fail the session over to BLE (ONY-1476). v0.3.25 adds a manual bridge update check, the pre-release opt-in and one-tap pre-release bridge upgrades over Wi-Fi, and rejects an FF14 batch whose record count exceeds one notification. v0.3.24 skips TCP when Wi-Fi is off and retries busy CCCD writes. It persists the Pi bridge token in secure storage and adds hand-tracking diagnostics to test bundles. v0.3.23 adds Pi bridge upgrades over the Wi-Fi daemon and background resume reconnects.

v0.3.14 is the first release on `unity-export-1.4`. That export starts VITURE's input subsystem, so 6DoF head pose reaches the player camera. The Bench screen shows the live hand-joint skeleton and a 6DoF head-pose travel indicator. A Neckband with hand tracking selects 6DoF automatically after the startup tracking probe settles. The stereo side-by-side panes follow live 6DoF head motion, with a recenter action and a zero-pose fallback.

v0.3.13 shipped on `unity-export-1.3` with a hand-only embedded VITURE UaaL and unexported Unity and vendor player activities. v0.3.12 shipped on `unity-export-1.2`. It pinned the Unity player to OpenGL ES 3, so VITURE's display provider no longer took the Vulkan stop path. Its loader gate starts VITURE's hand and input subsystems on a player that is not GLES3, and the display subsystem stays stopped. The hosted Unity view does not take D-pad focus, so the Flutter UI keeps it. The 0.3.11 automatic glasses detection and the XREAL cold-start fix with R8 keep rules still apply.

This page is the entry point: what the project is, what works, what has actually been checked on hardware, what is open, and what comes next. Anything not marked "checked" has not been run on hardware.

## What this project is

A pipeline from Windows Mixed Reality motion controllers to an Android or iOS device, built to end in gamepad-style 3DoF input:

```
WMR controller (L / R)                ESP32 (BTstack)                         Phone / Host (Flutter / Swift)
  Classic BT HID, ~200 Hz  ---->  decode IMU/buttons, bounded queue  ---->  BLE notify FF11 raw / FF12 decoded / FF14 batched
                                  repo: nightcinder/WMR_Bridge             fuse (Madgwick/Mahony), debug 3D view
                                                                           repo: nightcinder/wmr-companion
```

- **WMR_Bridge** (firmware, C, BTstack on ESP32): connects to both controllers over Classic Bluetooth HID, optionally decodes the IMU and inputs, and serves them over a BLE GATT service. Source of truth for the wire protocol.
- **wmr-companion** (this repo): a federated tree of twelve Dart packages at `0.3.0` plus the Swift `packages/WMRCompanionKit`, the visionOS app (`apps/wmr_visionos_app`), a minimal Flutter host (`example/`) and the reference app (`apps/wmr_companion_app`). The packages are `wmr_core`, `wmr_companion`, `wmr_ble`, `wmr_ws`, `wmr_fusion`, `wmr_tracking`, `wmr_tracking_dispatch`, `wmr_tracking_android_xr`, `wmr_tracking_viture`, `wmr_tracking_xreal`, `wmr_companion_ui` and `wmr_companion_hid_android`. They are publish-ready but not on pub.dev. The reference app connects to the bridge over BLE or Wi-Fi WebSocket, reassembles or parses the stream, fuses orientation on the host, shows a debug 3D view and link statistics, and records raw captures. It drives its connection through `ControllerService` directly. `example/` uses the `WmrCompanion` facade. Connect scans the LAN for Pi bridges with `WmrWsDiscovery` and offers an opt-in `CompositeBleTransport` link (TCP first, BLE GATT fallback). Diagnostic bundles carry a `device_environment.json` snapshot (USB, displays, OpenXR features) and the guided bench validates each pose-capture cell's speed. The Wi-Fi bridge is host-tested only until the Pi hardware sitting (see `WMR_Bridge` `docs/PI_BRIDGE.md` and run sheet `docs/runs/sheets/bench.md`).
- Android and iOS are both in scope for v1 (the owner settled iOS 18 as the floor, `docs/LIBRARY.md` §13). Debug-mode 3DoF tracking first, gamepad mapping later.
- Third-party: `universal_ble` (BLE), `vector_math`, Riverpod, Flutter. The firmware is derived from BlueKitchen BTstack and keeps its non-commercial license; this app is MIT.

## How the work is run

- Two repos, small PRs, squash merges, CI on both (app: format, analyze, test, package tests, debug APK artifact; firmware: host tests).
- Firmware work needing the real ESP setup is done by a session on the desktop machine, directed through project threads (the "Director" issue, WMR_Bridge #3, was closed on 2026-10-22; reopen it if a session on that machine is needed again). App work is done by headless agent sessions in git worktrees.
- Hardware runs (flashing, controllers, phone) are done by the project owner, who pastes serial and app output; results are recorded in the docs as "user-reported". Agents do not flash and do not describe anything as verified unless a hardware result was reported.

## Current state

### Pre-release line (0.3.27): silent-stream warning

The BLE transport reports a silent link as stalled. `wmr_core` keeps the arrival time of each bridge's last accepted record and marks a subscribed, connected bridge stalled after 3 s without one. A record that arrives clears the mark at once, and a closed stream is reported disconnected. The report is warn-only, so nothing disconnects (ONY-1532, #339).

`WmrCompanion.link` forwards `ControllerService`'s `stalled` and
`silentFor` fields through the existing one-second link polling. The reusable
`LinkStatusView` and the reference app's per-bridge debug rows display
`no data for N s` only while the subscribed, connected stream is stalled
(#358). The reference app keeps its existing two-second bridge polling. Resumed
records and disconnects clear the warning; no reconnect policy or stall
threshold changes. Host tests cover the facade lifecycle and both widget
paths. Hardware validation of the three-second threshold against a real wedge
and an idle power-off (#199) remains open.

### Current release (v0.3.26, 2026-11-16)

| Item | Value |
|---|---|
| Tag / commit | `v0.3.26` (release tag) at `dedc41d69bb1b8c036d0121b76088fa8f5ca05d5` |
| Previous release | `v0.3.25` (release tag) at `51ad45560c909978dbd3d7a0ac3d1dfe1aaf8ffd` |
| Pre-release tag / commit | `v0.3.27-rc.5` (pre-release tag) at `dd08090b4e308b25dfb48bb848c480039d3c1f89`, published 2026-11-30. Candidates since v0.3.26: `v0.3.27-rc.1` to `v0.3.27-rc.5` |
| App version | `0.3.26+34` (`versionName 0.3.26`, `versionCode 2034` for `arm64-v8a`). Previous release: `0.3.25+33`. The latest pre-release and `main` carry `0.3.27+35` (`versionName 0.3.27`, `versionCode 2035` for `arm64-v8a`). The Dart packages are `0.3.0` |
| Android artifact | `wmr-companion-0.3.26-unified-arm64-v8a.apk`, size 431,284,283 B, SHA-256 `6bcc78c7d099e283aff3dc8b8cca6f69be541fe8ad76a8b167750a4a7139dfa9` (verified against the published release asset). Previous release artifact: `wmr-companion-0.3.25-unified-arm64-v8a.apk`, size 431,284,283 B, SHA-256 `310c30eeb5d83276f9afe5eb4fda61cfbe60609b67c814dd88dc165b62bc8c55`. Latest pre-release artifact: `wmr-companion-0.3.27-rc.5-unified-arm64-v8a.apk`, size 431,480,891 B, SHA-256 `1f310df27a6babef0a49f46ad4c648155922e37a4b7c828ee118d1c0164f0dd9` |
| Flavor | `unified`: one shared Unity `unityLibrary` carrying VITURE 0.9.0 and XREAL 3.1.0, with the vendor selected at runtime. Per-vendor flavors were dropped in 0.3.2, and the unified flavor is the only one published |
| Signing | Project release key (signed by CI on `v*` tags). Updates in place across release builds |
| Install identity | Release APKs share `com.onyxlens.wmr_companion` and update in place. Debug builds carry the `.debug` suffix (`com.onyxlens.wmr_companion.debug`) since 0.3.3, so they no longer collide with the release APK. A phone holding a pre-0.3.3 debug or locally signed build must be uninstalled once first (`docs/RELEASE_SIGNING.md`) |
| Launch-crash fixes (0.3.1–0.3.2) | XREAL display stub kept in the release dex. Glasses model check deferred to the Unity start handshake. VITURE starts when the glasses model is not reported and requires stereo 3D. One launcher icon on Unity flavors |
| Hardware | **No VITURE or XREAL tracking path has run on hardware.** Tracking rates, Android permissions and runtime vendor dispatch are unverified. The signed APKs have only passed CI and export checks. Android XR runs exist: the 0.3.15 and 0.3.16 builds on a Google Aura, and the 0.3.27 build's 2026-11-29 capture, ran for pose-filter captures (`runs/sheets/pose-filter.md`) |
| Licence gate | Pinned `unity-export-1.4` (SHA-256 `da077615c7925a37fea7c41f8815ff2ff25e760b7c5c4be3c04f84a7467bfae3`), read from the private `nightcinder/viture-sdk` since ONYX-98; owner approved SDK redistribution (with historical 1.0 export `945bd425…`) |

Release notes: [`v0.3.26`](https://github.com/nightcinder/wmr-companion/releases/tag/v0.3.26), [`v0.3.25`](https://github.com/nightcinder/wmr-companion/releases/tag/v0.3.25) and [`v0.3.27-rc.5`](https://github.com/nightcinder/wmr-companion/releases/tag/v0.3.27-rc.5). v0.3.26 is the signed release cut at commit `dedc41d`. It makes the Wi-Fi transport detect a half-open TCP connection and, when a pong misses the liveness timeout, close the stalled socket and fail the session over to BLE; a TCP loss that lands while a transport switch or an upgrade activation holds the route is remembered and retried when the route is released (ONY-1476). v0.3.25 is the signed release at commit `51ad455`. It adds the manual bridge update check and the pre-release opt-in, one-tap pre-release bridge upgrades over Wi-Fi only when the daemon's `hello` advertises both upgrade capabilities, rejects an FF14 batch whose record count exceeds one notification, and disables Android backup with API 31+ data extraction rules (ONY-1395, ONY-1396, ONY-1403-1405, ONY-1435-1439). v0.3.27-rc.5 is the latest pre-release at commit `dd08090`. Its notes list every change since v0.3.26, and [`CHANGELOG.md`](../CHANGELOG.md) carries the same release-level summary under `0.3.27+35`. Build matrix and export installer details are in [`tracking/BUILDS.md`](tracking/BUILDS.md) and [`apps/wmr_companion_app/android/unity/README.md`](../apps/wmr_companion_app/android/unity/README.md).

### Milestones (see [PLAN.md](PLAN.md))

Work is planned across milestones M10–M15 (see `HANDOFF.md` §7 and `docs/PLAN.md`). The earlier milestones (M1–M6: scaffold, GATT stream, 3DoF orientation, latency screen, iOS probe) established the baseline pipeline; active work is organized under M10–M15:

| Milestone | Scope | State |
|---|---|---|
| **M10: Library v1 & API freeze** | Package extraction, FF16 version reporting, reference app move to `apps/`, publish readiness | Twelve Dart packages at `0.3.0` (`wmr_core`, `wmr_companion`, `wmr_ble`, `wmr_ws`, `wmr_fusion`, `wmr_tracking`, `wmr_tracking_dispatch`, `wmr_tracking_android_xr`, `wmr_tracking_viture`, `wmr_tracking_xreal`, `wmr_companion_ui`, `wmr_companion_hid_android`) and Swift `WMRCompanionKit` extracted; FF16 version reading landed (#46); reference app moved to `apps/wmr_companion_app` (#53); pub workspace, strict publish dry-run, and export boundary tests landed (#54; `docs/PUBLISHING.md`). `0.3.0` is publish-ready but not on pub.dev (owner hold), and the phase-5 iOS 18 device gate was waived for the release line : iOS is CI-compiled but not hardware-verified. **Open:** Publish readiness / final owner authorization to publish to pub.dev (M10.6). |
| **M11: Two bridges as a product** | Flasher variants, browser installer, per-bridge attribution, auto-reconnect | Multi-bridge support landed in `ControllerService` (#34). Per-bridge attribution on records, stats, links, and latency CSV export landed (#51). Complete as engineering: firmware flasher variants and browser installer merged (`WMR_Bridge` #40) and hosted at `https://nightcinder.github.io/WMR_Bridge/` (`v0.1.0-rc1`), per-bridge auto-reconnect and HID resume merged (#60). **Open:** Hardware bench verification (Sitting B′ / Sitting B) remains open. |
| **M12: The verification campaign** | Empirical hardware verification across campaign index | **Open.** Campaign index (`WMR_Bridge` `docs/runs/README.md`, #42): Sitting A (latency v2 closed 2026-11-07: Stay Flutter; tracking quality open), Sitting P (Pi bridge; Pi 3B+ available, owner-run rows not yet recorded), Sitting R (RIGHT-alone asymmetry, `right-asymmetry.md` #41), Sitting B′ (one board `--variant left`), Sitting C (robustness + PC HID), Close-out, and Sitting B (two bridges: parked, no second Classic ESP32). |
| **M13: Release and distribution** | Tagged release, compatibility matrix, bridge security, documentation | Companion signed release APKs on `v*` tags since 0.3.0. Current full release `v0.3.26` (`wmr-companion-0.3.26-unified-arm64-v8a.apk`), previous release `v0.3.25`, latest pre-release `v0.3.27-rc.5`, project-key signed. Debug builds use the `.debug` package. [Release notes](https://github.com/nightcinder/wmr-companion/releases/tag/v0.3.26). Firmware `v0.1.0-rc1` prerelease and hosted browser flasher are live (M13.1 prerelease done. Plain `v0.1.0` waits on M12). The compatibility matrix is merged in both repos (#59, `WMR_Bridge` #45 and #49. M13.2 done). M13.3 security decision recorded for 0.3 (LESC+bonding, matching firmware 0.3.0. See above). M13.4: the companion README was rewritten in plain English against the current state (#407); `WMR_Bridge` is outside this repo. |
| **M14: Raspberry Pi Wi-Fi host bridge** | WebSocket transport (`wmr_ws`), companion app Wi-Fi entry, LAN discovery, Wi-Fi compatibility row, P-campaign | `wmr_ws` package (#61 / M14.1) and app host:port connection UI with TLS/token support (#62 / M14.3) landed. Connect now scans the LAN for Pi bridges with `WmrWsDiscovery` and offers an opt-in `CompositeBleTransport` link (TCP first, BLE GATT fallback). The companion saves the FF13 bridge token in platform secure storage and remembers the authenticated FF16 endpoint (`host`/`port`/`bridge_id`), so the next launch reconnects to that bridge by default, authenticates with Bluetooth off, and redials a dropped link without a restart (with the launch/resume paths). `wmr_ws` now uses mutual HMAC-SHA256 challenge-response (`version: 2`) when the daemon offers `authMode: "challenge"`, verifies the server proof before opening the session, and refuses silent downgrade to legacy plaintext bearer-token auth on non-loopback `ws://` without explicit one-shot per-host consent (host-tested only; no hardware claim). Wi-Fi bridge is host-tested/loopback-only until the Pi hardware sitting (P6). `BleTransport` is GATT-shaped but keeps its name for `0.1.0` (owner decision on no rename). |
| **M15: PSVR2 Sense controller framework** | PSVR2 Sense support in firmware and companion | Firmware framework merged in `WMR_Bridge` #46; PSVR2 support is compiled into every image on current firmware `main` (there is no `WMR_CFG_PSVR2_SUPPORT=0` opt-in switch). Proposed in `WMR_Bridge` #317 (unmerged at the time of writing, host-tested only): `0x31` CRC-32 checks, two-part Feature `0x05` calibration reads and calibrated FF12/FF14 decode. The companion adds a standalone PSVR2 parser in `wmr_core` with per-controller 10/3 tick unwrapping, and raises the Dart and Swift reassembler frame limits to 80 so 79-byte PSVR2 frames reassemble; the Dart side is host-tested, the Swift test is added but not run here, and nothing has run on a PSVR2 controller. M15.2–15.4 app integration and hardware verification parked (owner has no PSVR2 controllers). |

### Security posture for 0.3

Firmware 0.3.0 requires **LE Secure Connections with bonding** on the BLE link (`WMR_Bridge` `docs/SECURITY.md`), and the companion now has to survive the Android pairing flow. The companion itself adds no new security mechanism; it relies on the bridge's link security and on the OS pairing UI. This is an explicit posture, not a claim that the bridge is hardened.

- **BLE side:** every data characteristic except FF16 is `WRITE_ENCRYPTED` (the readable ones also `READ_ENCRYPTED`); CCC writes inherit the requirement, so notifications cannot be enabled on an unencrypted link. The bridge sends a Security Request on connect and disconnects a central that is not bonded within 30 s. Pairing is Just Works (no display/keypad on the ESP32), so the link is encrypted but not MITM-protected; pair in a private place and check the phone's paired-device entry afterwards. FF16 (firmware version) stays readable before pairing so a client can check compatibility. Only one phone is served at a time; a second central is disconnected on connect. Bonds live in the LE device DB in NVS. The FF10 UUIDs are still experimental and unchanged, so a 0.2 companion still discovers a 0.3 bridge.
- **CI scanning:** betterleaks, semgrep and the public-content check run on every PR and on a push to `main`, and dependency review on every PR, as steps of one job, `betterleaks`. A finding fails the job, and `betterleaks` is a required check. One tool's failure does not stop the others. GitHub secret scanning and Dependabot alerts are on. Dependabot alerts cover the pub lockfile, workflow actions and the Gradle dependencies of the app and the example. `.github/workflows/dependency-submission.yml` submits the Gradle graph on each push to `main`, so those alerts come after the merge, and the private Unity export's dependencies are not in it.
- **Residual BLE risks:** Just Works pairing is not MITM-protected; anyone in range can take the phone slot by pairing first; the device stays discoverable; there is no rate limiting or per-app authorization beyond the bond.
- **Classic Bluetooth side (controllers):** unchanged. The bridge pages controllers by inquiry and is not Classic-discoverable; controllers are identified by HID name, which is not authentication and can be spoofed while a hand has no stored address. Secure Simple Pairing numeric comparison is accepted automatically (test convenience, no MITM protection); legacy PIN requests are rejected.
- **Raspberry Pi side:** the daemon serves a plaintext WebSocket with a shared token. Loopback is the default, and a non-loopback bind requires a token. When the bridge announces `authMode: "challenge"` with a valid 32-byte nonce, the companion authenticates both ends with mutual HMAC-SHA256 (`version: 2`) without sending the token on the wire, and refuses silent downgrade to the legacy bearer-token message on non-loopback `ws://` without explicit one-shot user consent (host-tested only; no hardware claim). Challenge-response authenticates both ends but does not encrypt the stream, so terminate TLS externally (stunnel/nginx, `wss://`) or use a trusted WPA2/WPA3 LAN; the app shows this warning in the Wi-Fi connect panel. Upgrade and authentication must each complete within 5 s.
- **Platform security:** ESP32 flash encryption and secure boot remain **off** (irreversible eFuse burn, owner approval gate pending); Raspberry Pi secure boot is out of scope. Anyone with physical access can read keys and replace firmware. Treat a stolen board as burned.
- **Before wider use (open):** cut over the UUIDs per `WMR_Bridge` `docs/BLE_MIGRATION.md`; terminate TLS on the Pi; enable flash encryption and secure boot through the approval gate; add rate limiting and per-central authorization if the bridge leaves the owner's environment.

### What has been checked on hardware (user-reported)

| Item | Result |
|---|---|
| FF12 `device_ticks` unit | 100 ns (ticks/wall about 1.0016 and 1.0083); consecutive records about 4.99 ms apart, about 200 Hz nominal |
| Gyro scale | rad/s |
| Accel magnitude at rest | about 9.9 to 10.2 (so the scale is about 10, not 9.81; open) |
| FF11/FF12 mutual exclusion | Second enable refused with ATT error 0x80; switching by writing 0 to the active CCC first works; below MTU 59 nothing is sent and `mtu_skip` counts; recovery after MTU raise works |
| Axis mapping (sensor to 3D view) | Checked visually in the app's 3D view: world X right = -sensor Y, world Y up = +sensor X, world Z toward user = +sensor Z. Not measured numerically |
| Phone transport | MTU 517 with High priority; no fragment errors, no sequence gaps on the phone in captures |
| FF15 echo round trip | Two 120 s runs on FF14 at MTU 517, 15 ms interval, both controllers: 479 of 479 pings answered each, no timeouts. 2026-10-22: min 22.4, p50 40.8, p95 72.8, p99 97.1, max 151.9 ms; ESP32 turnaround p50 0.43 ms, max 7.5 ms. 2026-10-24 on WMR_Bridge `v0.1.1` with this app at `0.1.0`: min 18.6, p50 40.5, p95 73.6, p99 102.5, max 125.3 ms; turnaround p50 0.40 ms, max 63.5 ms (two pings over 10 ms). A one-pass stream ladder the same day gave p50 40.5 ms FF14, 44.8 FF11, 44.3 FF12 and 61.6 none, 479 of 479 answered each; the two repeats are not run. One run, one position and one phone each; details and what they do not show in [LATENCY.md](LATENCY.md) |

### The main open problem: upstream report loss

Reports are lost between the controller and the ESP32 (Classic Bluetooth), before the ESP32 assigns sequence numbers, so sequence numbers cannot show it. It is visible from device-tick deltas (`dev_missing`, `last5s`).

Bench runs of 2026-10-22 (user-reported, controllers still on a table at one position, MTU 517, 15 ms connection interval; `last5s` per hand):

| Run | LEFT | RIGHT |
|---|---|---|
| No phone connected | 9 to 11 % | 9 to 11 % |
| FF12 every report (N=1), first run | 22 to 25 % | 36 % |
| N=1, repeat | 19 % | 28 to 36 % |
| FF12 every 2nd report (N=2) | 18 to 20 % | 14 to 15 % |
| FF12 every 4th report (N=4) | 18 to 20 % | 12 to 13 % |

What this suggests (one position, one session, one ESP32, one phone):

- BLE notification airtime costs RIGHT a lot of reports and the effect repeated. Halving the notification count recovers most of it. FF12 v2 batching (several records per notification, new characteristic FF14) is being built on that basis.
- LEFT loses about 10 percentage points more as soon as a phone streams, independent of N, so its extra loss is not caused by notification volume. Not explained. Candidates still to test: `CONFIG_BTDM_CTRL_AUTO_LATENCY`, Bluetooth modem sleep (steps in WMR_Bridge `docs/BUILD_WINDOWS.md`).
- RIGHT is the weaker link in other measurements too (lower link quality at similar RSSI).
- Distance matters: with the controllers far from the ESP32 the loss was higher.

FF14 against FF12, A/B/A (2026-10-22, user-reported; nRF Connect as the client for every phone run, MTU 517, 15 ms interval, `last5s` mean over 5 s rows from 35 s to 101 s of each run, controllers on the table and not moved at all between runs):

| Run | Stream | LEFT | RIGHT | Notes |
|---|---|---|---|---|
| 0 | no phone | 13.4 % | 11.5 % | LEFT a little above the 9 to 11 % of the earlier no-phone runs |
| 1 | A: FF12, N=1 | 19.5 % | 33.6 % | in line with the earlier N=1 runs |
| 2 | B: FF14 | 20.9 % | 20.7 % | mean batch 6.7 records, max 9, 27 % of batches sent full; about 48 notifications/s against about 300/s on FF12 |
| 4 | A again: FF12, N=1 | 27.1 % | 23.9 % | the second A (the run sheet numbered it 3) |

What this does and does not show:

- FF14 delivered the stream with no queue drops (`drop=0`, queue high-water mark 31, FF12 reached 35 to 36) and the counters add up: `rx = tx + q` per hand, `tx` over both hands equals `records_in_batches` (33995), `notify` equals `batches_tx` (5078). That is B3 and B5 for one run each; B4 (phone-side sequence gaps) was not run.
- RIGHT on FF14 (20.7 %) is below the first FF12 run (33.6 %) and the second FF12 run (23.9 %) is close to it. The second A moved 9.7 points away from the first with the controllers not moved, so run-to-run variation is as large as the FF14 difference and the FF14 effect on RIGHT cannot be separated from it. The direction matches the decimation runs; the A/B/A does not demonstrate it.
- LEFT: 19.5, 20.9, 27.1 % in order. It rose through the session and the FF14 run sits between the two FF12 runs, so FF14 shows no effect on LEFT. This agrees with the earlier finding that LEFT's extra loss does not follow notification volume. LEFT RSSI was about 4 dB weaker in runs 2 and 4 than in run 1 (about -30 and -27 against -26).
- Run 4's cumulative figures include a stretch without a phone, so only `last5s` is comparable.
- Single-controller runs with the phone on FF14 at MTU 517, on the firmware of WMR_Bridge PR #21 (FF13 streaming fix), user-reported, 5 to 8 min each: LEFT alone about 0.5 %, RIGHT alone about 10.8 %, both connected about 19 % each (same build and position). In a long run, RIGHT's loss fell from about 20 % to about 11 % when LEFT went to sleep. Working hypothesis, not proven: the two Classic links and the phone compete for the ESP32's radio. Tracked in WMR_Bridge issue #18 and addressed by multi-bridge support (M11).
- The 2026-10-24 app run (`0.1.0` app, WMR_Bridge `v0.1.1`) measured tick loss LEFT 21.0 % and RIGHT 15.2 % over 120 s of FF14 with both controllers, inside this spread (one run, position not recorded; [LATENCY.md](LATENCY.md)). It does not change the #18 picture.

Details and the raw numbers: WMR_Bridge `docs/DECODING.md` ("Investigation notes: upstream report loss") and `docs/TESTING.md`.

### Other open items

| Item | Where |
|---|---|
| Accel scale 9.81 vs 10; temperature and battery scales; buttons, trackpad, trigger ranges | WMR_Bridge `docs/DECODING.md` "Unknown" |
| Stick rest offset (RIGHT y about 0.148 at rest): dead zone / learned centre | Done (#7): pure-Dart `StickNormalizer` per hand with configurable radial dead zone (default 0.05), learned rest centre, manual re-centre, and debug controls; not yet tested on hardware ([PROTOCOL.md](PROTOCOL.md) "Stick dead zone and learned rest centre") |
| Missing-report definition differs between app and firmware | Done (#7): tick delta missing-report calculation unified to match firmware (`wmr_devloss.c`: median of deltas within 1.5x 10th-percentile over 256-delta window); not compared against live bridge |
| Yaw drifts (no magnetometer); gyro bias estimated from the first stationary second | Known limitation |
| FF13 controller calibration blob | Firmware merged (WMR_Bridge #16, #17); both blocks read to READY on a bench run (user-reported). App: client, CRC check, de-obfuscation and JSON parsing built and unit tested with synthetic data and now seen on real blocks, a "Read config" button on the debug screen read both blocks over FF13 with CRC OK (LEFT 7147 bytes 8bc13223, RIGHT 7148 bytes 75e8ab85) and decoded gyro and accelerometer calibration with Monado's key (user-reported 2026-10-22; mix matrices near identity, Rt rotations mirrored between hands); the Monado XOR key table is not in the repo; calibration applied behind a per-hand switch in fusion (#27, default off), not yet run on hardware ([PROTOCOL.md](PROTOCOL.md) "FF13 config block in the app") |
| FF16 bridge firmware version | Read-only UTF-8 string with no terminator (at most 31 bytes; WMR_Bridge #38). Read once after connect; publishes WmrProtocolVersion (firmware version and FF11–FF17 feature matrix) on WmrLinkSnapshot and WmrCompanion.protocol (#46; note: HANDOFF.md §5/§10 predates #46 merge). Tested against fake bridge; not yet run on hardware |
| FF17 controller scan and control | Firmware merged (WMR_Bridge #70, tag `v0.1.1`): 1-2 byte commands (discover, connect, disconnect, forget addresses, forget bond) and a 20-byte status v2. App: parser, result-code handling, `ControllerControlClient`, fake-bridge support and a "Controller control" panel on the debug screen (per-hand state, scan, connect/disconnect, forget addresses/bond, scanning warning). The `WmrCompanion` facade wraps the client as `controllerStatus`, `readControllerStatus()` and `sendControllerCommand()`. Unit and widget tested, **not yet run on hardware** ([PROTOCOL.md](PROTOCOL.md) "FF17 controller control in the app") |
| Round trip: where the 40 ms goes (phone write and notification delivery, air, notification traffic). Needs an FF11/FF12 run and a run with no stream at the same position; the screen now has a no-stream latency mode and a stream selector (PR #28, built, **not yet run on hardware**) | [LATENCY.md](LATENCY.md) "First hardware run", "Run sheet" |
| Controller discovery by name instead of compiled-in addresses (done; addresses are stored in the ESP32's NVS) | Firmware merged (WMR_Bridge #14); checks D1-D11 reported as passed by the project owner (user-reported, 2026-10-22, no output pasted) |
| BLE pairing/encryption (LESC+bonding) required in 0.3 (firmware 0.3.0) | [Security posture for 0.3](#security-posture-for-03), `WMR_Bridge` `docs/SECURITY.md` |
| Remaining firmware bench checklists (FF12 5-7, 11, 12, 15-18; L1-L5; B4, B6-B11; C7; X-series done) | WMR_Bridge `docs/TESTING.md` |
| Checks still not run, with commands and pass criteria | WMR_Bridge `docs/runs/sheets/closeout.md` |

The `universal_ble` PHY and connection-interval gaps are closed as a platform limit (#20). No upstream change is planned. `wmr_ble` caches the connection interval from Android's update callback and resets it per connection attempt (#383); iOS shows `unknown` because CoreBluetooth has no API, and PHY is not observable on BLE 4.2 firmware.

## Roadmap: M10–M15

The roadmap is governed by [PLAN.md](PLAN.md) and [HANDOFF.md](../HANDOFF.md) §7. The sequence of work:

1. **M10: Library v1 & API freeze**:
   - Twelve Dart packages at `0.3.0` (`wmr_core`, `wmr_companion`, `wmr_ble`, `wmr_ws`, `wmr_fusion`, `wmr_tracking`, `wmr_tracking_dispatch`, `wmr_tracking_android_xr`, `wmr_tracking_viture`, `wmr_tracking_xreal`, `wmr_companion_ui`, `wmr_companion_hid_android`) and Swift `WMRCompanionKit` extracted and tested. No vendor adapter has run on hardware.
   - FF16 bridge firmware version reading landed in #46 (`WmrProtocolVersion`).
   - Reference app moved to `apps/wmr_companion_app` in #53 (M10.5).
   - Dart pub workspace, export-boundary checks, and strict publish dry-run landed in #54 (`docs/PUBLISHING.md`).
   - **Open:** Publish readiness / final owner authorization to publish to pub.dev (M10.6).
2. **M11: Two bridges as a product**:
   - Multi-bridge support in `ControllerService` landed (#34).
   - Per-bridge attribution on records, stats, links, and latency CSV export landed in #51.
   - Firmware flasher variants and browser installer merged (`WMR_Bridge` #40) and hosted at `https://nightcinder.github.io/WMR_Bridge/` (`v0.1.0-rc1`).
   - Per-bridge auto-reconnect and HID resume merged.
   - Complete as engineering; hardware bench verification (Sitting B′ / Sitting B) remains open.
3. **M12: The verification campaign (Open)**:
   - Turn run sheets into empirical hardware answers across campaign index (`WMR_Bridge` `docs/runs/README.md`, #42):
     - *Sitting A (one bridge, no reflash):* latency v2 closed 2026-11-07: **Stay Flutter**; tracking quality remains open.
     - *Sitting P (Pi bridge):* Pi bridge hardware verification (Pi 3B+ available; owner-run rows not yet recorded).
     - *Sitting R (one board, no purchase):* RIGHT-alone asymmetry (`right-asymmetry.md` #41).
     - *Sitting B′ (one board):* one board `--variant left`.
     - *Sitting C:* robustness soak and gamepad HID checklist on a PC.
     - *Close-out:* remaining not-yet-run checks.
     - *Sitting B (two bridges):* multi-bridge A/B/A/B on two ESP32s : **parked**, no second Classic ESP32.
     - *Write-ups:* #18 disposition, M7 decision, M8 defaults, STATUS in both repos.
4. **M13: Release and distribution (Open)**:
   - **Companion `v0.3.3` signed unified APK:** tagged and published 2026-10-30 at `9505043`, project-key signed, debug builds on the `.debug` package, install/uninstall recovery documented; launch-crash and flavor fixes in 0.3.1–0.3.2. No hardware validation on VITURE or XREAL.
   - **Companion `v0.3.14` signed unified APK:** tagged at `a9b0ddc` and published 2026-11-02 with `wmr-companion-0.3.14-unified-arm64-v8a.apk` (430,490,614 B, SHA-256 `8fc914b38d2f6af581d960f6656d291e091a5c7a4574ceb04fbc775ac8107062`). First release on `unity-export-1.4`, which starts VITURE's input subsystem so 6DoF head pose reaches the player camera. Adds the Bench hand-joint skeleton and head-pose travel indicator and stereo side-by-side panes that shift against live head motion. No hardware run.
   - **Companion `v0.3.15`, `v0.3.16`, `v0.3.17`, `v0.3.18` and `v0.3.19` signed unified APKs:** published 2026-11-03 to 2026-11-09. v0.3.15 documents the six-run pose capture protocol and cuts the guided bench to it. v0.3.16 detects Android XR before USB IDs and guards the vendor Unity player. v0.3.17 adds report-only Semgrep, gitleaks and Dependabot scans and the six-run pose-filter corpus. v0.3.18 publishes the GATT latency probe on tags. v0.3.19 adds pure-Dart LAN discovery, a `CompositeBleTransport` TCP-to-BLE fallback, a native visionOS app scaffold, and CI scanning with CodeQL, OSV and MobSF, and removes the GATT latency probe. The 0.3.15 and 0.3.16 builds ran on a Google Aura Android XR headset for pose-filter captures. The 0.3.17, 0.3.18 and 0.3.19 APKs have only passed CI and export checks.
   - `v0.1.0-rc1` prerelease and hosted browser flasher are live (M13.1 prerelease done; plain `v0.1.0` waits on M12).
   - Compatibility matrix published in both repos keyed on FF16 (#59, `WMR_Bridge` #45 & #49, M13.2 done).
   - **M13.3 bridge security decision:** recorded for 0.3: LESC+bonding on the BLE link (firmware 0.3.0), Pi bridge plaintext with a bearer token plus TLS externally, flash encryption and secure boot still off (summary above and in `WMR_Bridge` `docs/SECURITY.md`).
   - **M13.4 README rewrite:** the companion `README.md` was rewritten in plain English against the current state (#407); `WMR_Bridge` is outside this repo.
5. **M14: Raspberry Pi Wi-Fi host bridge (In progress)**:
   - **M14.1 `packages/wmr_ws`:** WebSocket transport implementing `BleTransport` seam over `ws://<host>:8765/wmr` (merged #61).
   - **M14.3 App Wi-Fi bridge entry:** host:port connection UI, optional token authentication, TLS switch, loopback checks (merged #62).
   - **M14.4 Connect LAN discovery:** the Connect screen scans the LAN for Pi bridges with `WmrWsDiscovery` and offers an opt-in `CompositeBleTransport` link (TCP first, BLE GATT fallback).
   - **M14.5 Companion docs and publish order:** Update docs (`README.md`, `STATUS.md`, `PLAN.md`, `LIBRARY.md`, `PUBLISHING.md`) and publish waves for the `wmr_ws` package; record that `BleTransport` is GATT-shaped, and that its name is settled for `0.1.0` (owner decision: no rename).
   - **Open:** Empirical P-campaign verification on physical Raspberry Pi hardware (P1–P10). Wi-Fi link is host-tested/loopback-only until the Pi sitting.
6. **M15: PSVR2 Sense controller framework**:
   - PSVR2 Sense firmware framework merged in `WMR_Bridge` #46 and PSVR2 support is compiled into every image on firmware `main` (there is no `WMR_CFG_PSVR2_SUPPORT=0` opt-in switch).
   - Proposed in `WMR_Bridge` #317 (unmerged at the time of writing, host-tested only): firmware checks CRC-32 on `0x31`, reads Feature `0x05` calibration in two parts after wake, and applies calibrated decode to FF12/FF14 when valid. The companion adds `packages/wmr_core/lib/protocol/psvr2.dart` (CRC, calibration assembly/math, per-controller 10/3 tick unwrapping and frame decoder) and raises the Dart and Swift reassembler limits to 80 bytes so 79-byte PSVR2 frames reassemble.
   - Dart host tests cover the parser and tick unwrapping; the Swift reassembly test is added but not run here. Nothing has run on a PSVR2 controller; the app does not yet integrate the PSVR2 parser or read FF13 for PSVR2.
   - M15.2–15.4 app integration and hardware verification parked (owner has no PSVR2 controllers).

## 6DoF tracking framework (2026-10-25)

`packages/wmr_tracking` and `WmrCompanion.attachTrackingSource` add a vendor-neutral seam for headset head/hand tracking and fuse it with the controller IMU. The deep dive, vendor capability matrix and adapter recipes are in [TRACKING.md](TRACKING.md). The research now covers Android XR, XREAL, RayNeo, Rokid and VITURE, and concludes that Kotlin plugins and Unity-as-a-Library both fit in a Flutter plugin package; VITURE hand tracking requires the Pro Neckband. Three vendor adapters ship in this repo (`packages/wmr_tracking_android_xr`, `packages/wmr_tracking_viture`, and `packages/wmr_tracking_xreal`, plus `packages/wmr_tracking_dispatch` and `packages/wmr_tracking_unity`). Android XR has run on hardware: the 0.3.15 and 0.3.16 builds ran on a Google Aura, and the 2026-11-29 corpus ran from the 0.3.27 build (`8ff1265`). No VITURE or XREAL tracking path has run on hardware yet. The implemented paths are:

- `runtimeController` (reserved; no runtime tracks WMR controllers),
- `handAnchor` (palm/grip plus a grip offset; needs Android XR, XREAL Air 2 Ultra or a VITURE Pro Neckband),
- `headRelative` (head pose plus a learned head-local offset; **not** true positional tracking),
- `orientationOnly` (the existing 3DoF behaviour).

The honest current state is that the companion still ships 3DoF. Calling it 6DoF requires an adapter and the hardware gates listed in [GATES.md](tracking/GATES.md#gates-before-calling-this-6dof).

**Named 1.0 path (2026-10-28): XREAL Air 2 Ultra**, hosted by an existing Beam Pro or Samsung S24-or-later phone; VITURE (Luma Ultra + Pro Neckband) is the fallback and needs two purchases. The `v0.2.1` unified APK was checked host-side: merged `CAMERA`/`HAND_TRACKING`/`HEAD_TRACKING` declarations, both vendor runtimes, and the shared-runtime session classes are present. Nothing was installed or started. Decision and open gaps: [tracking/PREFLIGHT.md](tracking/PREFLIGHT.md).

### VITURE host, permissions and stereo 

VITURE hand tracking is not a phone feature. It needs a **VITURE Pro
Neckband** as the Android host (wireless ADB) and **Luma Ultra** glasses;
3DoF models (`One`, `OneLite`, `Pro`, `Pro2`, `Luma`, `LumaPro`,
`LumaCyber`, `Beast`) are rejected by the adapter. An unreported model is
not an error: `create()` succeeds and the Unity `start` handshake reports the
real model. `v0.3.19` ships this path.

- **Host requirement:** the app runs on the Neckband, not on a paired phone.
  The glasses must report `LumaUltra`; otherwise the path is `unsupported`.
- **Permission set:** the VITURE slice requests `android.permission.CAMERA`
  only (declared with `android.hardware.camera` optional). The Android XR
  slice requests `CAMERA`, `SCENE_UNDERSTANDING_COARSE`, `HAND_TRACKING`
  and `HEAD_TRACKING`; it does **not** request
  `SCENE_UNDERSTANDING_FINE` ("Precise movement and area data"), which is
  only needed for fine scene geometry. Each failure names its boundary in
  `TrackingException.stage` (`permissions`, `sessionCreate`,
  `sessionConfigure`, `trackingStart`).
- **Stereo behaviour:** the VITURE XR loader must render in stereo 3D
  (SpaceWalker mode). The export assigns both loaders and disables
  **Initialize XR on Startup**; the selected loader is initialised on `start`,
  and `start` fails closed with `unavailable` from a 2D/mono player. The stereo mode is fixed by the loader at
  initialisation and is read-only (`multiPass`, `singlePass`,
  `singlePassInstanced`, or `unknown`). The hosted scene reports
  `playerHosted` → `loaderStarted` → `firstFrame`; if no loader starts
  within 10 s or no frame renders within 20 s it sends a typed
  `unavailable` error carrying `stage=... stereo=... playerHosted=...`.
  The `start` reply and `capabilities` carry `playerHosted`,
  `stereoMode` and the last `stage`. The stereo camera rig keeps
  `stereoTargetEye = Both`, can build opt-in depth markers at
  1.5/2.5/3.5 m (off by default, because the embedded export can render
  their built-in material as the magenta error shader), and reports the
  first frame only after the loader started, so a recorded `firstFrame`
  proves stereo frames flow. Nothing here has run on hardware;
  all of it is unverified.

### Hand-anchor pose filter (2026-10-29)

 kept the One Euro structure and required a constant change. The structural half is in place: the fuser now filters hand anchors on the anchor sample's own clock, once per new anchor sample, and holds the value between samples. Filtering the display tick had inflated the speed estimate. `minDt` now follows the anchor rate (about 11 ms at 90 Hz) instead of the 240 Hz IMU; `maxDt` stays 100 ms.

**The tuning constants are unchanged and not chosen by reasoning.** `minCutoff = 1 Hz`, `beta = 0.02` and `dCutoff = 1 Hz` remain the published defaults because no grid point passed. The grid harness (`packages/wmr_tracking/tool/pose_filter_tune.dart`) evaluates all 4,264 points of `filter-spec` rev 4 section 7, selects the passing point with the lowest drift jitter `J_D`, and writes the full grid plus per-capture before/after metrics. A winner on a bar-limiting grid edge is inconclusive: the harness extends that axis 50 % and reruns both. Its committed test vectors are synthetic placeholders, clearly marked `kind: synthetic`; they exercise the harness and are not a tuning result.

Two complete 6-run corpora and one five-run corpus have arrived, all Android XR. The first two ran on a Google Aura; the 2026-11-29 corpus ran from the 0.3.27 build (`8ff1265`). The 2026-11-03 corpus (app 0.3.15 at `591ac18`) has `J = 1.514 mm` against 0.5 mm and `J_D = 7.576 mm` against 0.75 mm. The 2026-11-05 corpus (app 0.3.16 at `903f03f`) improves S to `J = 1.009 mm`, but D is unscorable: its median speed is 1.16 cm/s and no sample survives the 10-50 cm/s gate after warm-up. The 2026-11-29 corpus is the first with a braced still run and an in-band drifting run: `J = 0.554 mm` (range 0.554-0.558), `J_D = 8.602 mm` (range 8.602-8.843) at a median 25.2 cm/s, and lag 10 / 1 / 7 ms on slow / medium / fast. No full 4,264-point grid has a **passing point** and the grid cannot move the 2026-11-29 result; the 2026-11-05 `J` spread is 0.005 mm, so the filter is not limiting. Under the rev 5 note (Option C), Android XR records `J` and `J_D` as the runtime floor and does not gate them; lag gates and passes with margin (2026-11-29: 1 ms medium, 7 ms fast, against 20 ms). Both earlier builds predate this branch's rev 4 bench prompts, so the tester was told to brace an arm and "wander slowly" rather than rest a forearm on a table and move at 10-50 cm/s; that is why both captures miss the protocol. The SteamVR visible-jitter check and the VITURE and XREAL captures remain open in #271. Corpora, addendum, grids and before/after tables: [runs/sheets/pose-filter.md](runs/sheets/pose-filter.md).

## Not yet run on hardware (as of 2026-12-07)

Close-out checks reported by the project owner on 2026-10-22 (user-reported, one-line answers, no details): the Connect screen shows MTU 517; the gamepad checks in [GAMEPAD.md](GAMEPAD.md) "worked"; the gamepad settings were saved across an app restart; the flash of `main` worked. C7 (`WMR_CFG_FF13_READ=0`): a `STREAM` paste with both FF13 states 0, `other=0`, and RIGHT streaming at 181/s (`last5s` 10.7 %, one controller only; LEFT had no ACL link). That agrees with C7 for RIGHT, but the build hash was not stated and LEFT was not tested, so C7 is recorded as partly reported. Built and unit-tested only, until reported:

- The **0.2.1 unified APK** on a VITURE or XREAL device: runtime vendor selection, the vendor tracking rate/permissions, and both SDKs coexisting in one process. The artifact passed export-level and host checks only; it is debug-signed.
- The **0.3.3 signed unified APK** on a VITURE or XREAL device: project-key signing, the debug `.debug` package coexisting with the release package, runtime vendor selection, tracking rates, permissions, and both SDKs coexisting in one process. The artifact passed CI/export checks only; no hardware run.
- The **0.3.7 signed unified APK** on a VITURE or XREAL device: project-key signing, the debug `.debug` package coexisting with the release package, runtime vendor selection, tracking rates, permissions, stereo 3D Unity player hosting, and both SDKs coexisting in one process. The artifact passed CI/export checks only; no hardware run.
- Bluetooth HID output on a phone and a host (skipped).
- FF14 checks B4 (phone-side sequence gaps) and B9, and B6-B8, B10, B11.
- A round-trip rerun at a fixed position, and on FF12, FF11 and with no stream (the screen now supports all four via PR #28 no-stream latency mode and stream selector; not yet run).
- FF13 IMU calibration applied in fusion behind a per-hand switch (PR #27).
- Stick dead zone, learned rest centre, and unified missing-report definition (PR #7).
- FF16 firmware version read on a live bridge (PR #46).
- Per-bridge attribution on multi-bridge hardware (PR #51).
- Wi-Fi bridge streaming on a physical Raspberry Pi (host-tested / loopback-only with `--replay` in PR #61 and PR #62; pending Pi hardware sitting P1–P10).
- `BleTransport` name: settled. The owner decided to keep `BleTransport` for `0.1.0` (it is GATT-shaped but wraps third-party libraries); the name is unchanged in `0.3.0`.
- Headset head/hand tracking on any device, and every vendor adapter path in [TRACKING.md](TRACKING.md): Android XR permissions/session, XREAL Unity hand tracking, RayNeo ARDK head pose, Rokid UXR gestures, VITURE Carina pose/stereo frames and VITURE Neckband Unity hands. The framework itself is unit-tested only.
- The pose-filter constants on real anchor traces. Three Android XR corpora exist. No grid point passes and Android XR's `J` and `J_D` are recorded as its runtime floor under the rev 5 note (Option C); lag passes. The VITURE and XREAL captures remain open (#271). The constants are still the published defaults.

## Where things are

| Topic | File |
|---|---|
| Plan and architecture rules | [PLAN.md](PLAN.md), `CLAUDE.md` |
| Reusable Flutter library: package split, facade API, phases | [LIBRARY.md](LIBRARY.md) |
| Package publishing and dry-run validation | [PUBLISHING.md](PUBLISHING.md) |
| App-side protocol decisions, FF12 in the app, axis mapping | [PROTOCOL.md](PROTOCOL.md) |
| Raw capture format and screen | [CAPTURE.md](CAPTURE.md) |
| Latency screen, CSV/JSON export format | [LATENCY.md](LATENCY.md) |
| Gamepad mapping, settings, output options | [GAMEPAD.md](GAMEPAD.md) |
| Android flavors, unified export and current release | [tracking/BUILDS.md](tracking/BUILDS.md), [`apps/wmr_companion_app/android/unity/README.md`](../apps/wmr_companion_app/android/unity/README.md) |
| Firmware wire protocol (source of truth) | WMR_Bridge `docs/PROTOCOL.md` |
| Decoding, timing, loss investigation, unknowns | WMR_Bridge `docs/DECODING.md` |
| Firmware counters and log lines | WMR_Bridge `docs/COUNTERS.md` |
| Bench checklists | WMR_Bridge `docs/TESTING.md` |
| Run sheets and raw logs | WMR_Bridge `docs/runs/` |
| Handoff (rules, environment, lessons, cleanup list) | [../HANDOFF.md](../HANDOFF.md) |
| iOS companion app framework & native probe | [IOS.md](IOS.md) |
| Headset camera research | [CAMERAS.md](CAMERAS.md) |
| Headset head/hand tracking research and 6DoF framework | [TRACKING.md](TRACKING.md) |
| Windows build and flash | WMR_Bridge `docs/BUILD_WINDOWS.md` |
