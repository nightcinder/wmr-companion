# Changelog

All notable changes to the WMR Companion Dart packages. Each package also
keeps its own changelog. This file records the release as a whole.

## Unreleased

- `wmr_core`: bound FF13 config reads to the firmware's 16 KiB
  `WMR_CFG_MAX_BLOCK` (16384 bytes). The Dart parser rejects an oversized
  `total_len` with `ConfigParseError.totalTooLarge`, and `ConfigClient`
  validates a READY first window (offset 0, bounded positive total, and
  exactly `min(total_len, 496)` data bytes) before allocating the blob,
  returning `ConfigReadFailure.inconsistent` for malformed windows. The Swift
  `WMRCompanionKit` parser and calibration reader enforce the same limit and
  window shape. Host-tested Dart; Swift tests not run here.
- `wmr_ble`: concurrent `connect` calls for one device coalesce onto a single
  in-flight setup, and a queued duplicate setup never replaces or disconnects
  an already-ready session. The in-flight attempt is checked before the ready
  session so a caller during stream setup observes the attempt's outcome.
  Disconnect, link loss and radio off stop new callers from joining a doomed
  attempt, while a separate marker keeps `subscribe` behaviour during setup
  unchanged.
- Releases build on GitHub-hosted runners. A tag is now scanned by MobSF, in a
  container inside the job, before anything of it is published: a high-severity
  finding that the last release did not have stops it (ONYX-84). `libglasses.so`
  comes from a private repository through a read-only deploy key.
- The release signing key and the VITURE deploy key are secrets of a `release`
  environment that only a `v*` tag can use, after the owner approves the run.
  Only admins can create `v*` tags. The release dex check on pull requests needs
  no secret any more: it signs with a throwaway key and links a stand-in for the
  Unity export, so the real vendor code is first built by the tag (ONYX-231).
- The pinned Unity export now comes from the same private repository, not from a
  public release of this one: VITURE's licence allows it only inside the APK
  (ONYX-98).
- `wmr_core`: add a standalone pure-Dart PSVR2 protocol parser
  (`packages/wmr_core/lib/protocol/psvr2.dart`) for 79-byte `0x31` frames and
  Feature `0x05` calibration: CRC-32 checks, two-part calibration assembly in
  either order, Monado calibration math with the zero-span guard,
  calibrated/default decode (firmware fallback scales) and the `CALIBRATED`
  flag. `Psvr2TickTracker` unwraps the raw 32-bit IMU tick counter per
  controller and converts at exact 10/3 `device_ticks` per IMU tick (Monado
  `IMU_TICKS_TO_NS`), with a reset for reconnect. Raise `wmrMaxFrame` from 64
  to the spec value 80 and Swift `WMRCompanionKit`'s `maxFrameSize` from 64 to
  80 so 79-byte PSVR2 frames reassemble on Android, iOS and visionOS.
  Host-tested Dart only (Swift tests not run here); never run on PSVR2
  controllers, and the app does not call the parser yet.
- Wi-Fi bridge authentication (`wmr_ws`, `wmr_companion`, companion app):
  implement mutual HMAC-SHA256 challenge-response (`version: 2`, WMR_Bridge
  `docs/PROTOCOL.md` P6) so the saved token never crosses the wire when the
  bridge offers `authMode: "challenge"`, and verify the server proof before
  marking a session ready or passing stream data on. Refuse silent downgrade to
  the legacy plaintext bearer-token message over non-loopback `ws://` unless
  the user explicitly consents for one dial of that single `host:port`
  (never persisted, never inherited by reconnects, failovers, upgrade probes,
  or other hosts). Identity failures and challenge `auth_failed` / close 4401
  never invalidate the saved token; identity failures use their own backoff
  counter and never trigger token-mismatch notices. Host-tested only; no
  hardware claim.
- Connect screen: while a Wi-Fi bridge is connected, the LAN scan and host/port/token entry collapse into a one-line summary with a "Connection options" button, so "Run guided bench" sits near the top (ONY-1885). UI visibility only; discovery and transport logic unchanged.
- Wired the `wmr_core` raw IMU recorder (`ImuLogRecorder`, `ImuLogFileSink`,
  and `ImuLogStore`) into the companion app's Connect screen so testers can
  start and stop `.wmrimu` recordings during a session without affecting the
  receive path or per-hand counters.
- Recorded `transport_switch`, `controller_connected`, and
  `controller_disconnected` events into active `.wmrimu` sessions, and
  included saved `.wmrimu` files under `imu/` in exported `TestBundle`
  archives (ONY-1857).
- `DroidDeckXrSink` and `DroidDeckOutput` enforce strictly increasing
  per-hand `sampleTimeNs` across FF14 batches, idle hands, 250 ms staleness
  clamping, transport clock switches, and stream restarts (ONY-1854).
- App updater: update checks and APK downloads are now bounded. Release and
  checksum documents have an 8 s overall deadline. The APK download has a 30 s
  deadline for response headers and a 30 s body stall timeout between chunks,
  so a slow but progressing download can finish while a stalled one is
  aborted. On expiry the HTTP client is aborted, the download fails with
  `AppReleaseException`, any partial APK is deleted, and the controller leaves
  its busy state so the update can be retried (#429). Host-tested only; no
  device install run.

## 0.3.27+35

WMR Companion release candidate. It carries the changes merged since
v0.3.26 (#335, #338, #339, #340, #341, #342).

- The BLE transport watches the adapter's availability stream: when the
  radio goes off it clears every session locally, reports `bluetoothOff`
  per bridge and keeps the wanted subscriptions for the redial. The app
  parks its reconnect campaign while the radio is off and dials each
  dropped bridge once through the ordinary connect path when it returns,
  so the service is rebuilt and the stream re-subscribed; a composite
  Wi-Fi session carried on its BLE leg parks at radio-off too, while a
  TCP-carried session keeps re-dialing over Wi-Fi (ONY-1557).
- The controller reports a silent BLE link as stalled: it keeps the
  arrival time of each bridge's last accepted record and marks a
  subscribed, connected bridge stalled once it has been silent for 3 s.
  A record that arrives clears the mark at once and a closed stream is
  reported disconnected; the report is warn-only, so nothing disconnects
  (ONY-1532).
- `wmr_core` gains a token-stamped UDP fallback for DroidDeck: when the
  abstract socket fails and a pairing token is supplied, it connects a
  loopback UDP socket to 127.0.0.1:29842 and stamps the token into every
  datagram at offset 32, claims included, and a reopen keeps the chosen
  transport and token (ONY-1524).
- The app adds token entry and persistence for the DroidDeck UDP
  fallback: the field seeds from the app-scoped token provider, an
  emptied field or an unchecked remember box clears the saved value, and
  the opt-out survives a restart (ONY-1525).
- A device whose only non-loopback interfaces are cellular answers no
  LAN: WWAN modem names such as `wwan0`, `rmnet_data0` and `pdp_ip0` are
  excluded from the LAN probe, so the composites skip the TCP probe and
  dial BLE (ONY-1556).

## 0.3.26+34

WMR Companion release. It carries the changes merged since v0.3.25 (#333).

- The Wi-Fi transport detects a half-open TCP connection: it pings the bridge
  after each answered pong and, when a pong misses the liveness timeout, closes
  the stalled socket and fails the session over to BLE. A TCP loss that lands
  while a transport switch or an upgrade activation still holds the route is
  remembered and retried when the route is released (ONY-1476).

## 0.3.25+33

WMR Companion release. It carries the changes merged since v0.3.24
(#294-#331), including those in release candidates 1 to 3.

- The Connect screen provides a manual bridge update check and a pre-release
  opt-in toggle. Stable builds remain the default target; opting in searches
  release candidate tags such as `0.3.27-rc.2`, and the choice is saved in local
  device storage across launches (ONY-1403, ONY-1405).
- The bridge release lookup reports the chosen tag, whether it is a pre-release,
  and the failure when there was one, instead of collapsing every outcome to
  "no update". It picks the highest published tag from the release list when
  pre-releases are opted in, and serves a repeated manual check from the
  previous request for 30 s (ONY-1404).
- The app can install a pre-release bridge build over Wi-Fi in one tap. It sends
  `{"type":"upgrade","channel":"prerelease"}` only when the daemon's `hello`
  advertises both `upgradeCapable` and `upgradePreReleaseCapable`; a legacy or
  tokenless bridge keeps the tag-pinned terminal command, and an accepted
  upgrade extends the reconnect campaign under a five-minute watchdog
  (ONY-1435, ONY-1437, ONY-1439).
- `wmr_ws` parses the `upgradePreReleaseCapable` hello capability, and
  `requestUpgrade(preRelease: true)` omits the channel field for a bridge that
  does not advertise it, so an older daemon receives the stable request
  (ONY-1435).
- `wmr_core` rejects a decoded FF14 batch whose record count exceeds the most
  one notification can carry, and the DroidDeck stream shows the transport's
  accepted and dropped packet counts instead of a locally incremented sent
  count (ONY-1396).
- The Android app disables backup and ships API 31+ data extraction rules that
  also refuse device-to-device transfer, closing the CodeQL backup alerts
  (ONY-1395).
- `docs/BRIDGE_UPDATES.md` documents manual bridge checks, stable and
  pre-release channels, one-tap pre-release upgrades, the fallback for legacy
  and tokenless bridges, and the tag-pinned Raspberry Pi install command with
  `sudo env` (ONY-1407, ONY-1439).
- CI keeps the Gradle build cache to one Android writer, bounds its entry, and
  resolves the workspace once for both iOS config checks (#324, #325, #328).

## 0.3.25+32

Release candidate 3 for the Pixel + Pi simultaneous BLE gamepad and Wi-Fi check
(ONY-1322). It carries the changes merged since v0.3.25-rc.2 (#320-#326).

- The Connect screen provides a manual bridge update check and a pre-release
  opt-in toggle (ONY-1405).
- Stable builds remain the default target. Opting in searches release candidate
  tags such as `0.3.27-rc.2` and surfaces tag-pinned terminal commands for
  Raspberry Pi bridge updates.
- `docs/BRIDGE_UPDATES.md` documents manual bridge checks, stable and
  pre-release channels, the tag-pinned Raspberry Pi install command, and package
  upgrades from release candidate to stable.
- The bridge release lookup reports the chosen tag, whether it is a
  pre-release, and the failure when there was one, instead of collapsing every
  outcome to "no update". It picks the highest published tag from the release
  list when pre-releases are opted in, and serves a repeated manual check from
  the previous request for 30 s (ONY-1404).
- `wmr_core` rejects a decoded FF14 batch whose record count exceeds the most
  one notification can carry, and the DroidDeck stream shows the transport's
  accepted and dropped packet counts instead of a locally incremented sent
  count (ONY-1396).
- The Android app disables backup and ships API 31+ data extraction rules that
  also refuse device-to-device transfer, closing the CodeQL backup alerts
  (ONY-1395).

## 0.3.25+31

Release candidate 2 for the Pixel + Pi simultaneous BLE gamepad and Wi-Fi check
(ONY-1322). It carries the changes merged since v0.3.25-rc.1 (#295, #297,
#300-#317).

- The Gamepad screen streams the mapped controllers to DroidDeck as
  experimental `v0` external 6DoF input, over the local `droiddeck-ext-xr`
  socket. Starting the stream disables the Bluetooth HID peripheral role.
  Stopping the stream restores the role only if the stream turned it off.
  Android HID peripheral mode breaks the local Bluetooth link DroidDeck needs.
  Position comes from the live 6DoF fuser when a tracking source is attached.
  Hands without a tracked position are sent rotation-only (ONY-1351).
- Add experimental DroidDeck v0 6DoF Unix domain socket transport sink and input
  API in `wmr_core` and `wmr_companion` (#300, #301). The sink connects to
  DroidDeck over an abstract Unix domain socket to stream controller poses,
  buttons, and axes to SteamVR.
- `docs/GAMEPAD.md` documents enabling the stream, the 3DoF fallback, the
  missing PadBridge claim, and how to build a testable APK (ONY-1351).
- The app checks GitHub Releases, verifies the unified APK's SHA-256, and
  installs the verified update through Android PackageInstaller, with a
  dismissible banner and a manual check (ONY-1364, ONY-1363, ONY-1365).
- `wmr_core` records the raw FF12/FF14 IMU stream to a CRC-32 binary log and
  reads it back with `WmrImuReader` (#307).
- DroidDeck stamps each hand's `sampleTimeNs` from the transport clock, sends
  the body-local view-frame angular velocity, and sends through a non-blocking
  four-slot queue that reopens the socket after 500 ms of failures (#309,
  #310, #311).
- The BLE transport releases a leaked candidate link, never closes a TCP probe
  that a switch or a newer dial owns, and keeps the BLE FF15 subscription and
  its CCCD open until the answers to pings already written on BLE drain
  (#308, #313). A Bluetooth connect failure now reports on the Bluetooth tab
  instead of leaving the retry campaign stalled (ONY-1394).
- `docs/IMU_LOG.md`, `docs/TIMELINE.md`, and `docs/TEST_PLAN_PI_WMR.md`
  document the IMU log format, the sensor timeline, and the Pi + WMR test
  plan; the shared golden vector file lands with them (#304).

## 0.3.25+30

Release candidate for the Pixel + Pi simultaneous BLE gamepad and Wi-Fi check
(ONY-1322).

- Connecting Wi-Fi, or switching to the Wi-Fi tab, no longer drops the bonded
  Bluetooth link. The app turns the FF11/FF12/FF14 notifications off and parks
  the session instead of calling `disconnect()`, so a later Bluetooth connect
  re-subscribes over the same link (ONY-1321).
- The run sheets document the Pro Neckband hand-tracking modes and the paired
  capture commands (ONY-1317).

## 0.3.24+29

WMR Companion release.

- With Wi-Fi off, a Bluetooth connect no longer waits on a LAN address that can
  only time out. The transport skips the TCP probe when no LAN interface is up
  and caps the probe at three seconds in total, sharing what is left across the
  candidate addresses, so the BLE leg opens at once (ONY-1309).
- A GATT notification setup that Android refuses with `WRITE_REQUEST_BUSY` is
  retried twice after a short settle, and an enable on a session that already
  holds the subscription shares it instead of queueing another CCCD write. A
  link whose CCCD write still reports busy is dropped and reconnected with a
  fresh session rather than looping, and a disconnect queues behind the GATT
  step in flight (ONY-1309).
- The companion saves the FF13 bridge token in platform secure storage and
  remembers the authenticated FF16 endpoint, so the next launch reconnects over
  Wi-Fi by default, authenticates with Bluetooth off, and redials a dropped
  link without a restart (ONY-1291).
- An exported test bundle carries the relay's hand-tracking diagnostics:
  effective rate, longest frame gap, per-hand presence and viewer pose sources
  (ONY-1315).

## 0.3.23+28

WMR Companion release. The in-app bridge upgrade needs a WMR_Bridge build that
advertises `upgradeCapable` (the Pi upgrade command); an older bridge
keeps the manual command.

- The Connect screen's update banner can start a Pi bridge upgrade over the
  connected Wi-Fi daemon. The app sends `{"type":"upgrade"}`, reports the
  daemon's `started`, `busy` or `error` result, and extends the reconnect
  campaign past its six attempts, bounded by a five-minute watchdog, so it
  comes back after the package install and daemon restart. A daemon that
  cannot upgrade, or is unreachable, gets the one-line
  `install.sh | sudo bash` command instead.
- Returning to the app after Android backgrounded it reconnects a bridge whose
  retry budget ran out. Disconnecting one bridge no longer suppresses the
  redial of another that drops, while an explicit disconnect and a manual scan
  still stay down on resume.

## 0.3.22+27

WMR Companion release, paired with WMR_Bridge `v0.3.23`.

- LAN discovery reports a multi-interface bridge once. Replies that share a
  `bridgeId` collapse into a single entry whose host list still carries every
  address, and the transport tries each candidate in turn.
- A Bluetooth session with a Pi bridge upgrades to Wi-Fi when the bridge
  answers the FF16 handoff with its LAN endpoint. The BLE leg stays open as the
  fallback, and a radio drop no longer tears the session down while TCP carries
  it.
- The Connect screen remembers the last bridge and auto-connects over the LAN
  on launch, to that bridge when it answers or to the only one a scan finds,
  and falls back to the stored hosts when discovery is blocked. A manual scan,
  a transport switch or a disconnect suppresses the automatic dial, and the
  remembered bridge can be forgotten.

## 0.3.21+26

WMR Companion release, paired with WMR_Bridge `v0.3.19`.

- The Unity SurfaceView no longer blacks out the player on the Pro Neckband.
  The window drops `windowIsTranslucent`, the embedded `SurfaceView`s stay on
  the application layer, and they no longer take focus, so Flutter keeps the
  key events.
- Unity and hand tracking start only when the Bench or Debug screen opens. The
  Connect screen no longer runs the tracking probe on launch, and the recenter
  control moved to the Bench screen.
- The external-test-user sheet warns against Device Mirroring and pins the
  `scrcpy --display-id=3` capture command.

## 0.3.20+25

WMR Companion release, paired with WMR_Bridge `v0.3.17`.

- The guided bench checks a pose capture's speed live: the active hand turns
  green inside the section 8 band and red outside it, with the measured speed
  and the band shown during the run. A separate validator scores a
  saved cell against the section 8 speed gate.
- The reference app scans the LAN for Pi bridges with `WmrWsDiscovery` and
  can opt into `CompositeBleTransport`: TCP first, BLE GATT as fallback, with
  the active leg shown on the Connect screen. The active leg and
  composite stick settings are recorded in diagnostic bundles and shown in the
  Debug and Latency screens.
- Diagnostic bundles include a USB, display and XR device environment snapshot
- CI adds Kotlin unit tests for the HID plugin, splits the release
  dex check into its own workflow, and makes the gitleaks, Semgrep and OSV
  scans blocking.

## 0.3.19+24

WMR Companion release, paired with WMR_Bridge `v0.3.15`.

- `wmr_ws` adds pure-Dart LAN discovery (UDP probe and mDNS), and
  `wmr_companion` adds `CompositeBleTransport`, which prefers the Pi's TCP
  link and falls back to BLE GATT, retrying TCP every 2 seconds. The fallback
  is opt-in for library hosts; the reference app still connects through the
  WebSocket transport directly. It is not yet tested on hardware.
- The Pi TCP/BLE fallback contract and LAN discovery are documented in
  `docs/LIBRARY.md` and `packages/wmr_ws/README.md`.
- A native visionOS app is scaffolded with an ARKit tracking seam, a SwiftUI
  dashboard and a 6DoF scene, with architecture, permissions and signing
  documented.
- The GATT latency probe is retired, and its tool and release packaging are
  removed.
- CI adds CodeQL and OSV dependency scanning to code scanning, and scans the
  published APK with MobSF plus a native-library inventory diff.

## 0.3.0

The first release since 0.2.2. All twelve packages move to 0.3.0 and their
inter-package constraints to `^0.3.0`. The reference app stays on its own
release line (`0.3.19+24`).

- FF16 protocol version and feature-matrix reporting in `wmr_core` and
  `wmr_companion` (`WmrProtocolVersion`, `WmrBridgeFeatures`).
- FF17 controller control in `wmr_core` (`ControllerControlClient`,
  `ControllerCommand`, `ControllerResult`, `ControllerStatusV2`) and the
  `WmrCompanion` facade, plus a reconnect backoff.
- Android XR head and hand tracking in `wmr_tracking` and
  `wmr_tracking_android_xr`, with dispatch across Android XR, VITURE and
  XREAL.
- VITURE and XREAL backends start when the glasses model has not been reported
  yet; the VITURE export requires stereo 3D (SpaceWalker).
- `wmr_ble` scans also list system-connected devices, so a bridge held as a
  HID gamepad is still discovered.
- `wmr_companion_hid_android` packs HID buttons in Android/Linux slot order,
  matching WMR Bridge firmware 0.3.3 and later.
- Android plugins migrate to AGP 9 built-in Kotlin and require Flutter 3.44 or
  later.

See `packages/*/CHANGELOG.md` for per-package detail.
