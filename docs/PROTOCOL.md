# BLE protocol: app-side notes

The wire format is defined in the firmware repo, not here:
[WMR_Bridge docs/PROTOCOL.md](https://github.com/nightcinder/WMR_Bridge/blob/main/docs/PROTOCOL.md),
[docs/ANDROID.md](https://github.com/nightcinder/WMR_Bridge/blob/main/docs/ANDROID.md),
`wmr_bridge.gatt`, `src/wmr_protocol.c`, `tests/test_protocol.c`.

This file records only what the app does with it. Where the two files
disagree, the firmware file is the wire contract and this one is wrong.

Last reconciled with WMR_Bridge `c7fa4ce` (v0.3.27-rc.1, 2026-11-12) on
2026-11-13. That pass changed documentation only; the statements about what
the app code does were checked against the Dart sources, not run. Statements
that were stale at that point (the stream carrying no bridge time, FF12 never
run on hardware, `CALIBRATED` always 0, no pairing, no FF16) are corrected
below. Hardware results are user-reported unless marked otherwise; the list is
in [STATUS.md](STATUS.md), "What has been checked on hardware".

## Mirrored firmware revision

The commit ids in this section say when each Dart file was first ported. They
are not the revision the app is in step with today; that is the line above.

`packages/wmr_core/lib/protocol/` mirrors WMR_Bridge commit `62b5177` (2026-10-21). When the
firmware protocol changes, update `packages/wmr_core/lib/protocol/`, the tests and this line
together. The FF12 parts (`decoded_record.dart`, the FF12 UUID) mirror the
`ff12-decoded-stream` branch at `8fcb6a1` (merged as `a0cba83`); see the FF12
section. The FF14 parts (`decoded_batch.dart`, the FF14 UUID and minimum MTU)
mirror `main` at `8f5921a`; see the FF14 section. The PSVR2 parser
(`psvr2.dart`) mirrors the CRC-32 and Feature `0x05` calibration work proposed
in WMR_Bridge #317 (`src/wmr_psvr2.{h,c}` and `tests/test_psvr2.c`; not merged
at the time of writing); see "PSVR2 parser" below.

| Firmware | App |
| --- | --- |
| `wmr_bridge.gatt` UUIDs, device name | `packages/wmr_core/lib/protocol/gatt.dart` |
| FF11 16-byte status read | `BridgeStatus.parse` (`packages/wmr_core/lib/protocol/bridge_status.dart`) |
| `wmr_proto_notification_capacity`, `wmr_proto_encode_fragment` | `notificationCapacity`, `encodeFragment`, `encodeFrame` |
| `wmr_reassembler_push` and its counters | `WmrReassembler.push` (`packages/wmr_core/lib/protocol/wmr_fragment.dart`) |
| `tests/test_protocol.c` | `packages/wmr_core/test/protocol/wmr_fragment_test.dart` (ported case by case) |
| `wmr_batch_parse`, `wmr_batch_max_count` (`src/wmr_batch.c`) | `parseDecodedBatch`, `batchMaxCount` (`packages/wmr_core/lib/protocol/decoded_batch.dart`) |
| `tests/test_batch.c` golden bytes and MTU table | `packages/wmr_core/test/protocol/decoded_batch_test.dart` |
| `samples/controller_frames.txt` | `apps/wmr_companion_app/test/fixtures/controller_frames.txt` (copy) |
| `tests/vectors/wmr_golden_v1.json` (shared golden vectors; WMR_Bridge, merged in PR #238 at `b71cbb0`) | `packages/wmr_core/test/fixtures/wmr_golden_v1.json` (identical copy), read by `packages/wmr_core/test/golden_vectors_test.dart`; fields in `packages/wmr_core/test/fixtures/README_golden.md` |
| FF16 firmware version, Pi endpoint document | `packages/wmr_core/lib/protocol/firmware_version.dart` |
| FF15 echo | `packages/wmr_core/lib/protocol/echo.dart` |
| FF17 control and status v2 | `packages/wmr_core/lib/protocol/controller_control.dart` |
| `src/wmr_psvr2.{h,c}`, `tests/test_psvr2.c` (proposed in WMR_Bridge #317, host-tested only) | `packages/wmr_core/lib/protocol/psvr2.dart`, `packages/wmr_core/test/protocol/psvr2_test.dart` |

The encoder is in the app only so `FakeWmrBridge` and the tests can produce
the exact notifications the ESP32 sends.

## App-side decisions

- **Timestamps.** The raw FF11 stream carries no bridge time: a 46-byte frame
  has the controller's tick counter inside it but no receive stamp. The
  decoded streams do carry bridge time: every FF12/FF14 record has
  `rx_time_us` (bridge receive clock) and `device_ticks` (controller clock).
  Independently of that, each notification is
  stamped by the transport with a monotonic clock (`BleNotification.receivedAtUs`);
  a reassembled frame carries the stamp of its last fragment, and every
  record of one FF14 batch shares the batch's stamp. How the three clocks are
  combined is specified in [TIMELINE.md](TIMELINE.md) (specified, not
  implemented).
- **Maximum frame.** The spec value is 80 bytes (`0 < total_len <= 80`,
  `WMR_CFG_MAX_FRAME`). The Dart reassembler uses `wmrMaxFrame = 80`
  (`wmr_fragment.dart`) and the Swift `WMRCompanionKit` reassembler uses
  `WMRConstants.maxFrameSize = 80`, so both accept WMR (46), Switch (50) and
  PSVR2 (79) frames and still reject a frame whose length field is above 80.
- **Sequence accounting** (`ControllerService`), per hand, using modular
  `sequenceDelta`: delta > 1 adds `delta - 1` to `gaps`; delta <= 0 counts as
  `outOfOrder` (duplicate, reorder, or ESP32 reboot). The first frame after
  subscribing sets the baseline and is not counted as a gap. On a decimated Pi
  BLE `FF14` stream (Option C profile, `50–100 Hz`), `sequence` advances by
  stride `N`, so `sequenceGaps` increments by `delta - 1` per stride while
  `TickTimer` (`window = 256`) settles `missingFromTicks` to `0` at steady
  state after the 256-delta rollover.
- **Requested MTU** 517 (`wmrRequestedMtu`), on every connect. The app must
  use the negotiated value it gets back. Not verified on hardware: Android 14+
  drives the MTU itself, so the result can differ from the request. On a Pi
  bridge with Option C load cuts active, the peripheral caps the negotiated
  MTU at `247` (at most 4 records per `FF14` notification).
- **Reconnects.** `ControllerService.start()` must run again after every
  reconnect (the bridge forgets subscription, MTU and priority).
- **Frame payload.** FF11 frames stay undecoded and feed the Capture screen
  and the raw debug view. Orientation comes from FF12 (see "FF12 decoded
  stream" below); the fake bridge in raw mode still runs on `SyntheticMotion`.

## Access: encrypted and bonded (firmware 0.3.0 and later)

Wire contract: WMR_Bridge docs/PROTOCOL.md, "Security and pairing". Since
firmware 0.3.0 the bridge serves only a central that is encrypted and bonded
(LE Secure Connections, Just Works, no MITM protection).

| Value | Without a bond |
| --- | --- |
| FF16 (firmware version; on a Pi the endpoint document) | readable |
| FF11 status read, FF13, FF17, and the CCC descriptor of FF11, FF12, FF13, FF14, FF15 and FF17 | refused with ATT `Insufficient Encryption` (`0x0F`) or `Insufficient Authentication` (`0x05`), which starts the OS pairing flow |

The bridge sends a Security Request on connect, disconnects a central that
has no bonded link within 30 s, and serves one phone at a time. A client
waits for pairing and retries the refused operation once. The Pi host bridge
keeps the same posture and accepts a new bond only while its pairing window
is open (WMR_Bridge docs/PI_BRIDGE.md).

## FF16: firmware version and the Pi endpoint document

Code: `packages/wmr_core/lib/protocol/firmware_version.dart`. Not part of the
stream exclusion and readable before pairing.

- **ESP32.** A UTF-8 version string of at most 31 bytes, no terminator
  (`0.3.19`, or a git-describe string from a local build).
- **Raspberry Pi.** A JSON object, `"type":"wmr_ble_endpoint"`, with
  `protocol`, `bridge_id`, `name`, `version`, `hosts`, `port`, `path` and
  `authRequired`: what a client needs to reach the bridge's WebSocket. It
  never contains the token. The 31-byte limit applies to its `version` value
  only.
- **FF13 on a Pi** returns, until a calibration cursor is written, a JSON
  session document (`"type":"wmr_ble_session"`) that can carry the WebSocket
  token; `CompositeBleTransport` reads it over the bonded link
  (`_readBleToken`). It must never be logged or shown.

Field tables: WMR_Bridge `docs/PROTOCOL.md` ("Linux/Pi host bridge differences", merged in PR #238 at `b71cbb0`).

## universal_ble 3.4.2 coverage

Read from the 3.4.2 source and `CHANGELOG.md` in the pub cache, not from
memory. Of the central-mode APIs this table names, only
`characteristicValueStream` changed signature from 3.2.0 (it gained an optional
`serviceId` filter in 3.4.0; callers omitting it, like `wmr_ble`, are
unaffected). Changes across 3.3.0–3.4.2 relevant to this table are fixes and
hardening: 3.4.0 tracks subscription state per characteristic instance, binds
Android pending operations and callbacks to the submitting GATT client, rejects
Android writes over 512 bytes with `invalidAttributeLength`, and deprecates
`disconnect`'s `queueId` argument (disconnect now bypasses the queue and
cancels unsent commands for the device with
`UniversalBleErrorCode.operationCancelled`); 3.4.1 reports `deviceDisconnected`
before lookup on disconnected devices and fixes Android `setNotifiable` error
handling when a CCCD write throws; 3.4.2 is peripheral-mode fixes plus Windows
skipping reserved HID over GATT service `0x1812` during discovery. The 3.2.0
Android fixes remain (dropping one characteristic's subscription no longer
disturbs another instance's, a service removal no longer breaks the client, and
value updates without subscribers are no longer errors).

| Need | API | Notes |
| --- | --- | --- |
| MTU | `requestMtu(deviceId, mtu)` | Returns the value the stack reports afterwards; the transport records that, never the request. Android 13 and older: one request per connection; Android 14+: the stack drives the MTU, later requests are ignored. iOS/macOS: the app cannot request an MTU, the OS value comes back (and is only meaningful after service discovery, which the package does on demand). Windows/Linux: query only. Web: unsupported. |
| Connection priority | `requestConnectionPriority(.., highPerformance)` | Android only; throws `notSupported` elsewhere, so the transport skips the call when `BleCapabilities.supportsConnectionPriorityApi` is false and `priorityRequested` stays null. When `skipHighPriorityForPiEndpoints` is true and `FF16` returns a `wmr_ble_endpoint` JSON document, the transport also skips this call so a Pi bridge keeps a `15–30 ms` interval (`priorityRequested` stays null). |
| RSSI | `readRssi` | Read on demand in `connectionInfo`. |
| Notifications | `subscribeNotifications`, `characteristicValueStream` | The value stream carries no timestamp; the transport stamps in its own listener. `onValueChange` has a platform timestamp, unused (not comparable across platforms, and the rule is to use our monotonic clock). Since 3.2.0 each characteristic's subscription is independent on Android, and since 3.4.0 subscription state and `characteristicValueStream` are scoped per characteristic instance (optional `serviceId`), so the FF11–FF15 subscriptions do not disturb each other. |
| Permissions | `hasPermissions`, `requestPermissions` | Handled by the plugin: Android 12+ BLUETOOTH_SCAN/BLUETOOTH_CONNECT (and older location) are requested from the activity, based on what the manifest declares; iOS via CoreBluetooth authorization. `permission_handler` is not needed and not added. Needs an activity in the foreground; denial throws `UniversalBleException`. |
| Bluetooth state | `getBluetoothAvailabilityState`, `availabilityStream` | Maps to `bluetoothOff` / `permissionDenied` (unauthorized) / `bluetoothUnavailable`. |
| Connection interval | `onConnectionParametersChange` | Android API 26+ only, a global static callback fired when the stack reports an update. `connectionIntervalUs` describes only the current link of that device: it is null from the start of each connect attempt until a report for that device arrives on that link, and returns to null on disconnect, failed or cancelled connect and link loss. Reports for a device without a live or in-progress link are dropped. Always null on iOS, and typically null on Pi endpoints where high-priority is skipped. Not queryable on demand. |
| PHY | none | Permanent hardware property, not a to-do: the bridge is a Classic ESP32 (Bluetooth 4.2), and 2M PHY is a Bluetooth 5.0 feature. A null `BleConnectionInfo.phy` means "not observable" by the stack/transport rather than "1M confirmed by reading". |

## Real transport (`UniversalBleTransport`)

Written against the package source and exercised in tests with a fake
adapter (`test/ble/`). It has since been used on a phone with an ESP32
bridge (user-reported, [STATUS.md](STATUS.md): MTU 517 with high priority, no
fragment errors, no sequence gaps on the phone in captures). The individual
steps listed here (scan filter, permission prompts, reconnects, the interval
callback) have no separate hardware record.

- `BleAdapter` (`lib/ble/ble_adapter.dart`) is the thin interface over the
  package; `UniversalBleAdapter` is the only file that imports
  `universal_ble`.
- `connect()` runs: permissions, radio state, link, `requestMtu(517)` (bounded
  by `mtuTimeout`, 5 s; record the result), `discoverServices` (bounded by
  `discoveryTimeout`, 10 s), check for FF10/FF11, bounded `FF16` read
  (`versionReadTimeout`, 5 s) when `skipHighPriorityForPiEndpoints` is true,
  the adapter supports the connection-priority API (Android), and FF16 is
  present, and `highPerformance` priority if supported and FF16 is not
  a `wmr_ble_endpoint` Pi bridge (Pi endpoints keep a `15–30 ms` interval).
  `subscribe()` then enables notifications; it is queued behind the setup, so
  it cannot run before the MTU result. All steps go through one serial queue.
  A failed MTU, non-timeout FF16 read, or priority request is a warning in
  `BleLinkStatus.warnings`. A timed-out MTU request, timed-out or failed
  service discovery, timed-out FF16 read, missing FF10/FF11, or failed link
  transitions to `connectFailed` or `serviceNotFound`.
- The sequence runs again on every `connect()`. After an unexpected drop the
  transport reports `connectionLost` and does nothing else; the UI offers
  Reconnect, which calls `ControllerService.start()` again. `start()` also
  resets the per-hand sequence baseline, since the ESP32 keeps counting
  while the phone is away.
- Scan matches the name `WMR Bridge` or service FF10 (the package ORs the
  filter conditions) and times out after 15 s with `scanTimeout` if nothing
  matched. Devices the platform already connected (for example a bridge the
  phone holds as a HID gamepad) no longer advertise, so the scan also lists
  `getSystemDevices()` results filtered by the same service; a failure there
  does not fail the scan. That enumeration runs before the 15 s timeout window
  starts, because Android opens a GATT link per system device to check the
  service and can take longer than the window with several connected devices.
- The FF11 status read is `readBridgeStatus`, on demand only.
- Failure states exposed to the UI: `bluetoothOff`, `bluetoothUnavailable`,
  `permissionDenied`, `scanTimeout`, `connectFailed`, `serviceNotFound`,
  `connectionLost`.
- Setup timeouts: `mtuTimeout` (5 s), `discoveryTimeout` (10 s), and
  `versionReadTimeout` (5 s) bound `requestMtu`, `discoverServices`, and the
  `FF16` endpoint check (`UniversalBleTransport` defaults, `#372` and
  ONY-1731). The package's `connect` call keeps its 60 s default timeout.

## FF12 decoded stream

**Firmware status: run on hardware, user-reported** ([STATUS.md](STATUS.md):
tick unit, FF11/FF12 exclusion and MTU behaviour). Gyro scale is not yet confirmed in a real rotation (see Open question 4). The rest of
this paragraph is the history of the port and predates those runs. Read
(read-only) from WMR_Bridge
PR 5, branch `ff12-decoded-stream`, head `8fcb6a1`: `docs/PROTOCOL.md`,
`docs/DECODING.md`, `src/wmr_decoded.{h,c}`, `src/wmr_decode.c`,
`src/wmr_stream_mode.h`, `tests/test_protocol.c`. While this app was being
written the PR was merged into WMR_Bridge `main` (merge commit `a0cba83`);
the spec text on `main` matches. The firmware's own text still says it is
host-tested and built but never run on hardware, and the app side has never
seen a real FF12 notification either. Everything below is the spec as
written, not a measurement. If the firmware changes, update
`packages/wmr_core/lib/protocol/decoded_record.dart`, its test and this section together.

| Item | UUID | Properties |
| --- | --- | --- |
| Characteristic | `0000FF12-0000-1000-8000-00805F9B34FB` | notify only, in service FF10; no read value |

### Record (version 1)

One notification is one complete sample, exactly **56 bytes**, no
fragmentation. Little-endian; floats are IEEE 754 binary32.

| Offset | Size | Field | Meaning |
| --- | --- | --- | --- |
| 0 | u8 | `version` | `1`; ignore records with another version |
| 1 | u8 | `hand` | 0 LEFT, 1 RIGHT |
| 2 | u8 | `flags` | bit0 `CALIBRATED`: set by the ESP32 for a Switch record decoded with a valid factory calibration; for PSVR2 records, set when decoded with a valid Feature `0x05` calibration once WMR_Bridge #317 is merged (proposed, not merged at the time of writing); 0 for WMR records and for PSVR2 records using default scales. Bits 1-3 are proposed (see "Protocol proposals") and 0 today |
| 3 | u8 | `buttons` | bit0 stick click, 1 home, 2 menu, 3 squeeze, 4 trackpad click, 5 BT pairing, 6 trackpad touch |
| 4 | u32 | `sequence` | same per-hand number as the raw FF11 frame it came from |
| 8 | u64 | `rx_time_us` | Bridge receive clock in microseconds: ESP32 `esp_timer_get_time()` at receipt; on a Pi a user-space stamp taken when the daemon reads the report. Diagnostics and clock alignment only, never the sample time |
| 16 | u32 | `device_ticks` | controller timer, 100 ns/tick, wraps at 2^32; the sensor clock |
| 20 | 3 x f32 | `gyro` | rad/s, raw sensor axes; uncalibrated for WMR, calibrated when `CALIBRATED` is set (Switch factory calibration, or PSVR2 valid Feature `0x05` once WMR_Bridge #317 is merged) |
| 32 | 3 x f32 | `accel` | m/s^2 (about 10.0-10.1 at rest for uncalibrated WMR, not 9.81), raw sensor axes; calibrated when `CALIBRATED` is set |
| 44 | i16 | `temperature_raw` | scale not established |
| 46 | 2 x i16 | `stick` x, y | -32767..32767 |
| 50 | 2 x i16 | `trackpad` x, y | -32767..32767, 0 when untouched |
| 54 | u8 | `trigger` | 0..255 |
| 55 | u8 | `battery` | raw, scale not established |

Golden bytes: `decoded_golden` in the firmware's `tests/test_protocol.c`; the
same array is in `packages/wmr_core/test/protocol/decoded_record_test.dart`, so firmware and app
are checked against identical bytes. Parser: `parseDecodedRecord`. It rejects,
like `wmr_decoded_unpack`, any length other than 56, a version other than 1 and
a hand above 1.

### Subscription

- FF11 and FF12 are **mutually exclusive**. While one CCC is enabled, a write
  that will enable the other fails with ATT application error `0x80`. To
  switch, write `0x0000` to the active CCC first, then enable the other.
- CCC state is per connection and resets on disconnect, so after every
  reconnect the app enables the wanted stream from scratch.
- Sequence numbers are shared across the two streams; a switch shows up as a
  gap (frames received while unsubscribed), not a reset.
- **Minimum ATT MTU 59.** Below it nothing is sent on FF12 and each report is
  discarded (`mtu_skip`). The app requests 517 and shows a fault when the
  negotiated MTU is below 59.

### Timing

- `dt` comes from `device_ticks`: `(ticks - prev) mod 2^32` ticks of 100 ns,
  valid while consecutive samples of one hand are less than 429.5 s apart.
  Ticks keep counting through lost reports, so a sequence gap is not a
  discontinuity and a larger `dt` is the true elapsed time.
- The 100 ns unit is from Monado's code and matches the hardware runs
  (user-reported: ticks over wall-clock about 1.0016 and 1.0083, records about
  4.99 ms apart).
- The two hands have unrelated tick origins; never subtract across hands.
- Discontinuity rule from the spec: compare `dt_ticks * 100 ns` with
  `delta(rx_time_us) * 1000 ns`; if they differ by more than about 100 ms,
  reset the filter for that hand (it is not known whether the timer restarts
  when a controller reconnects).

### Axes and units

`src/wmr_decode.c` applies no axis remapping: gyro and accel are the three
signed 24-bit words in report order, scaled (gyro `* 1e-5` rad/s, accel `/
49000`, Monado's factors), so the FF12 axes are the same sensor axes that
`tools/analyze_capture.py` reports from raw frames. Directions and signs of
those axes are **unverified** in the firmware's own docs
(`DECODING.md`, "Unknown"). Gyro scale in a real rotation is unconfirmed too.

### Not in this app yet

For uncalibrated WMR records the app uses the uncalibrated values; the gyro
bias is estimated by the app, and `temperature_raw`, `trackpad`, `trigger` and
`battery` are ignored apart from parsing them. `stick` is normalized (see "Stick centre").
Records flagged `CALIBRATED` (firmware-calibrated Switch, or PSVR2 when
WMR_Bridge #317 is merged) bypass the app's FF13 calibration step; the
companion does not yet request Feature `0x05` itself or apply PSVR2 calibration
in the app pipeline.

## FF13 config block in the app

Layout: WMR_Bridge `docs/PROTOCOL.md` "Controller config block, FF13"
(approved 2026-10-22). Firmware merged (WMR_Bridge #17); both controllers'
blocks read to READY on a bench run (user-reported: LEFT 7147 bytes crc32
`8bc13223`, RIGHT 7148 bytes `75e8ab85`). The debug screen has read both
blocks (user-reported 2026-10-22, see STATUS); before this change the
calibration was parsed and shown but not applied to the fusion.

| Piece | File |
| --- | --- |
| Wire format, CRC-32, cursor, golden bytes (cross-checked with the firmware's C code) | `packages/wmr_core/lib/protocol/config_block.dart` |
| De-obfuscation (skip 2 bytes, XOR `key[i % 1024]`) and JSON to calibration | `packages/wmr_core/lib/protocol/config_decode.dart` |
| Reads a hand's blob in 496-byte windows, checks CRC, polls while READING | `packages/wmr_core/lib/services/config_client.dart` |
| GATT read on the transport | `BleTransport.read` |
| FF13 in the fake bridge | `FakeWmrBridge(configBlobs:...)` |

A whole config block is at most 16384 bytes, the firmware's
`WMR_CFG_MAX_BLOCK` (`WMR_Bridge` `src/wmr_cfg.h`). The Dart and Swift window
parsers reject a larger `total_len` (`ConfigParseError.totalTooLarge`). Before
allocating the blob, `ConfigClient` also requires the first READY window to
have `offset == 0` and exactly `min(total_len, 496)` data bytes; an oversized,
zero-length, or misaligned first window fails as
`ConfigReadFailure.inconsistent`.

Not done, deliberately:

- **The XOR key table is not in this repository.** It is Monado's
  `wmr_config_key.h` (1024 bytes, Copyright 2021 Jan Schmidt, BSL-1.0) and is
  fetched, not committed: from `apps/wmr_companion_app`, run
  `dart run ../../tool/fetch_wmr_config_key.dart` once
  (or `--file` with a downloaded header); it writes the gitignored
  `apps/wmr_companion_app/assets/monado/wmr_config_key.bin`, which the app
  bundles on the next build.
  `loadConfigKey` reports a missing or wrong-size key as a status, never an
  exception. The decoder takes the key as an argument; tests use a synthetic
  one. CI runs the same script before building the debug APK (a failed
  download does not fail CI), so the CI APK carries the key and decodes a
  block; the key is in that build artifact only, never in git. The BSL-1.0
  notice ships with it as `apps/wmr_companion_app/assets/monado/NOTICE.txt`.
  The key is not needed for orientation: the 3DoF pipeline fuses the
  FF12/FF14 IMU stream and never decodes FF13, so a build without the key
  still tracks orientation and only the controller config block stays
  undecoded.
  This is the project's reading of the licence, not legal advice.
- **The debug screen now applies the calibration behind a switch** (default
  off), described in "Applying the calibration" below. It was not applied
  before that change.
- The JSON field names come from the firmware docs (from Monado); the real
  document has not been seen.

### Applying the calibration

The debug screen has a per-hand "Apply FF13 calibration" switch. It is
**default off**, is enabled only after a successful "Read config" for that
hand, and is not persisted (like the other debug-screen settings; only the
gamepad settings are saved). When it is on, `packages/wmr_core/lib/domain/imu_calibration.dart`
maps each raw sample before fusion:

```text
raw sensor axes
  -> mix matrix          M * v        (MixingMatrixTemperatureModel, model[4*i])
  -> add bias            + bias       (BiasTemperatureModel, model[0/4/8])
  -> inverse Rt          R^T * v      (Rt.Rotation, row major)
  -> axis mapping        sensor/body -> view (X right, Y up, Z toward viewer)
  -> runtime gyro bias   estimated and subtracted in the view frame
  -> wmr_fusion filter
```

The first three steps are Monado's per-sample order, from
`src/xrt/drivers/wmr/wmr_controller_hp.c` (`wmr_controller_hp_packet_parse`;
the same code is in `wmr_controller_og.c`), read at commit
`aa635fa755a779f8aee717647c44aa7282e6ca45`:
`math_matrix_3x3_transform_vec3` (mix), `math_vec3_accum` (the bias is
**added**), then `math_quat_rotate_vec3` with `P_oxr_acc.orientation` /
`P_oxr_gyr.orientation` from `wmr_config_precompute_transforms`
(`wmr_config.c`). Those poses are `P_oxr_wmr * inv(P_*_ht0)`; this port takes
the `inv(P_*_ht0)` part (the transpose of `Rt.Rotation`) and leaves the
WMR-to-OpenXR flip to the existing axis table, so the frame conversion is not
applied twice. Monado is BSL-1.0 (WMR driver files Copyright 2021 Jan
Schmidt); the port re-implements the arithmetic and copies neither Monado
source nor the config key.

CALIBRATED-flagged records (firmware already calibrated) are passed through
without FF13 calibration. The switch is off by default and has **not been run
on hardware**; whether the composed axis mapping is right for real blocks
(user-reported: mix matrices near identity, Rt rotations mirrored between
hands) is an open hardware question.

The runtime gyro bias is restarted when the calibration is turned on or off or
a new block is read, because the estimate is in the frame the gyro was in.
With the switch off, the old path is unchanged: sensor-frame bias subtraction,
then the axis table.

The calibration has no scale factor. Synthetic tests show that a pure rotation
preserves the accel magnitude, so it neither explains nor corrects the
about-10 vs 9.81 accel scale (WMR_Bridge #19).

## Switch calibration and burst timing

**Not verified on hardware.** The bridge driver is merged (WMR_Bridge
v0.3.11) but has never run on a Switch controller. These
are the `wmr_core` side of the Switch Joy-Con/Pro support
(`packages/wmr_core/lib/protocol/switch_calibration.dart` and
`switch_burst.dart`); the firmware half is WMR_Bridge.

Two known mismatches with the merged firmware, both to be closed by the
spec in WMR_Bridge `docs/SWITCH.md` (merged in PR #238 at `b71cbb0`; "Timing contract" and "Calibration blob
version 1, 44 bytes"; specified, not implemented; secondary priority):

- The firmware publishes a 42-byte blob (24 IMU + 18 stick bytes, no version
  or device-type byte). `SwitchCalibration.parse` accepts only the 44-byte
  layout below, so a Switch hand's calibration does not parse today.
- The firmware sends `device_ticks` = 0 in every Switch record.
  `SwitchBurstTimestamps` spaces the three records of one report but starts
  each report again from the bridge's tick value, so with a constant 0 the
  tick clock steps backwards once per report (read from the code, not run).
  The contract makes the bridge send advancing synthetic ticks.

The calibrated gyro factor also differs (936 here, 816 in the firmware's
`wmr_switch.c`); which is right has not been checked.

FF17 reports a Switch hand as model `2` (`ControllerModel.nintendoSwitch`).
For that hand only:

- **FF13 blob.** The bridge reads the controller's SPI factory calibration
  and packs it as 44 bytes:

  | Offset | Size | Meaning |
  | --- | --- | --- |
  | 0 | 1 | version, `1` |
  | 1 | 1 | device type: `1` Joy-Con (L), `2` Joy-Con (R), `3` Pro |
  | 2 | 24 | SPI `0x6020`: 6-axis factory calibration, 12 x int16 LE |
  | 26 | 9 | SPI `0x603D`: left stick factory calibration |
  | 35 | 9 | SPI `0x6046`: right stick factory calibration |

  The 6-axis values are accel origin X/Y/Z, accel sensitivity X/Y/Z, gyro
  origin X/Y/Z and gyro sensitivity X/Y/Z. `SwitchCalibration.parse` rejects
  a blob with another length, version or device type. Its `imuCalibration`
  returns the same `ImuCalibration` the WMR JSON block produces (with the
  nominal Switch scales, `4/16384` G and `0.06103` dps per count, that decoded
  FF12/FF14 records already carry), so a caller that has decoded either kind
  of block can use `ControllerService.setFf13Calibration` unchanged:
  `calibrated = M * raw + bias`. A zero factory denominator yields `null`,
  never a division by zero. The debug screen's "Read config" button detects
  the 44-byte blob before trying the WMR JSON path, so a Switch hand needs no
  config key and shows its factory values.
- **Stick blocks.** Left (`0x603D`) stores travel above the centre X/Y,
  centre X/Y, travel below the centre X/Y. Right (`0x6046`) stores centre X/Y,
  travel below the centre X/Y, travel above the centre X/Y. `normalize`
  removes the centre and rescales each half to its own end stop. The app's
  `StickNormalizer` is unchanged; the block is available for a caller that
  wants the factory limits.
- **FF12/FF14 timing.** One `0x30` report holds three 6-axis samples, and all
  three FF12/FF14 records share the raw frame's sequence number. The nominal
  spacing is 5 ms (a 15 ms Joy-Con push); a Pro Controller that pushes every
  8-11 ms fits three samples into that shorter period. With the hand marked
  as Switch (through FF17), `ControllerService` runs each record through
  `SwitchBurstTimestamps`, which gives the second and third samples
  `anchor + interval` and `anchor + 2 * interval`. The interval is taken from
  the offset the bridge already supplies, or from the previous burst's
  anchor-to-anchor period divided by three, clamped to 1-5 ms; the first
  burst of a stream uses the nominal 5 ms. Repeated records are not counted
  as out-of-order. Records that already carry the spacing are unchanged. The
  debug screen feeds the FF17 model in; a hand that is never marked Switch
  keeps the plain WMR tick path.

## PSVR2 parser (host-tested, not integrated)

`packages/wmr_core/lib/protocol/psvr2.dart` parses 79-byte PSVR2 `0x31` frames
and Feature `0x05` calibration reports, mirroring the firmware work proposed in
WMR_Bridge #317 (`src/wmr_psvr2.{h,c}`; not merged at the time of writing). It
is a standalone pure-Dart parser: the app's streaming pipeline, FF13 reader and
UI do not call it yet, and nothing here has run on a PSVR2 controller.

Protocol constants and math come from Monado's `pssense` driver:

- [Monado `pssense_protocol.h`](https://gitlab.freedesktop.org/monado/monado/-/raw/main/src/xrt/drivers/pssense/pssense_protocol.h):
  `INPUT_REPORT_ID_BLUETOOTH 0x31`, input CRC seed `0xa1`, 78-byte Bluetooth
  input report, Feature report length 64, Feature `0x05`
  (`CALIBRATION_DATA_FEATURE_REPORT_ID`), CRC seed `0xa3`, part IDs `0x00` and
  `0x81`, 116-byte `struct pssense_calibration_data` and its field offsets,
  and `struct pssense_input_report_common` field offsets.
- [Monado `pssense_driver.c`](https://gitlab.freedesktop.org/monado/monado/-/raw/main/src/xrt/drivers/pssense/pssense_driver.c):
  `pssense_handle_read` (CRC over input report and per-device tick
  accumulation), `pssense_get_calibration_data` (Feature `0x05` CRC and
  two-part read), `parse_pssense_calibration` (gyro and accel bias/scale
  formulas), and `IMU_TICKS_TO_NS` (`ticks * 1000 / 3` ns).

The fallback scales are firmware constants matching WMR_Bridge #317; the linked
Monado files do not define `PSSENSE_GYRO_SCALE_DEG` or `PSSENSE_ACCEL_SCALE`.

The bridge frame is 79 bytes: `0xa1` (HID DATA header), `0x31` (report ID), 77
payload bytes, then a little-endian CRC-32 at bytes 75..78. `psvr2InputCrcOk`
checks the length, header, report ID and CRC: standard reflected CRC-32
(polynomial `0xedb88320`, start/final XOR `0xffffffff`) seeded with `0xa1`,
covering the 74 bytes `frame[1..74]` before the CRC (Monado seeds `crc32_le`
with `0xa1` and feeds the 74 report bytes). A Feature `0x05` report is 64
bytes: ID `0x05`, part ID, 58 data bytes, then a little-endian CRC-32 at bytes
60..63, seeded with `0xa3` over the first 60 bytes.

`Psvr2CalibrationAssembler.addReport` accepts the two valid parts in either
order (part `0x00` at offset 0, part `0x81` at offset 58), ignores reports with
a bad CRC, ID, length or part ID, and returns `invalid`, `stored` or `complete`.
`Psvr2Calibration.parse` applies Monado's math to the 116-byte block:
`radPerSecRef = (ref1 + ref2) * 0.5 * pi / 180` (falling back to `3 * pi` if
not positive), gyro scale = `radPerSecRef / ((|plus - bias| + |minus - bias|) /
2)`, accel bias = `(plus + minus) / 2`, accel scale = `(1 / (plus - bias)) *
9.80665`; decoded value = `(raw - bias) * scale`. A zero or non-finite span
makes the block unusable (`null`), matching the bridge's guard against
infinite scales. Without a valid calibration the firmware fallback scales are
`pi / 1024` rad/s per gyro count and `9.80665 / 4096` m/s^2 per accel count,
and `CALIBRATED` stays clear.

`Psvr2InputReport.parse` and `parsePsvr2Frame` decode stick, trigger, buttons
(PS -> home, Share/Options -> menu, L1/R1 -> squeeze, L3/R3 -> stick click),
gyro, accel, `device_ticks`, temperature and battery. They require a
`Psvr2TickTracker` for that controller: it unwraps the raw 32-bit `imu_ticks`
with an unsigned delta, accumulates them, converts at 10/3 `device_ticks` per
IMU tick (`ticks * 1000 / 3` ns, Monado `IMU_TICKS_TO_NS`) and masks the result
to 32 bits. Keep one tracker per hand and call `reset()` on connect or
reconnect, so crossing the raw 2^32 wrap stays a normal delta instead of a
287.8 s jump. Malformed frames or a bad CRC are rejected without touching the
tracker. The app does not yet select this parser for `ControllerModel.psvr2`;
firmware decoded FF12/FF14 records are still what the app's pipeline consumes.

## FF12 in the app

**Not verified on hardware.** Everything here is built against the spec above
and exercised only with fakes (`FakeAdapter`, `FakeTransport`,
`FakeWmrBridge`).

### Stream mode and the CCC rule

- `ControllerService` has a `StreamMode` (`raw` = FF11, `decoded` = FF12,
  `batched` = FF14; see the FF14 section).
  `setMode` is a re-subscribe; `start()` repeats it after every reconnect.
- `UniversalBleTransport.subscribe` knows the two bridge streams are
  exclusive: it forgets the other one from the wanted set at once and, in its
  serial GATT queue, writes `0x0000` to the other CCC (if enabled) before it
  enables the new one. After a reconnect `_setup` enables only what is
  wanted, from scratch. `unsubscribe` writes `0x0000` on its own.
- Failures arrive as `BleStreamException` on the stream returned by
  `subscribe` and become `ModeFault`s on the service, shown as a red banner
  (connect screen and debug screen): `otherStreamActive` (ATT `0x80`),
  `disableFailed` (the previous stream cannot be turned off, so the new
  one was not tried), `enableFailed`, `mtuTooSmall` (negotiated MTU below 59).
  A refused `0x80` keeps the link `ready`; other enable failures still set the
  link to `connectFailed` as before.
- ATT `0x80` is recognised by `parseAttError` from the platform message
  ("ATT error: 0x80", "status 128", a bare `0x80`). **How `universal_ble`
  words that error on Android, iOS, Windows has not been seen**; if the code
  is not recognised the failure is reported as `enableFailed` with the raw
  message, never dropped. (On Android 128 is also `GATT_NO_RESOURCES`.)
- The Capture screen needs FF11: the connect screen's Capture button switches
  to raw first and does not open Capture if the switch was refused.

### Timing

- `dt` for the filter is `TickTimer`'s `(ticks - previous) mod 2^32 * 100 ns`.
  Arrival time is never used.
- The spec's discontinuity rule is applied per hand: `|dt_ticks * 100 ns -
  delta(rx_time_us) * 1000 ns| > 100 ms`, or `rx_time_us` going backwards,
  re-baselines the hand and resets the filter's internal state while keeping
  its orientation.
- A `dt` above 100 ms skips that filter step (`largeDtSkips`) and restarts the
  gyro-bias window. A `dt` of a few periods (lost reports) is integrated with
  its real value.
- **Missing reports** use the **firmware's definition**, so the app's number
  and the bridge's `dev_missing` (LINKLOG / `link:` line, WMR_Bridge
  `docs/COUNTERS.md`) mean the same thing. Read from `src/wmr_devloss.c`,
  `docs/COUNTERS.md`, `docs/DECODING.md` and `tools/analyze_capture.py`
  (`device_loss`) on `main`: each delta between consecutive reports spans
  `round(delta / period)` periods, so that minus one are missing; `period` is
  the **median of the deltas not longer than 1.5x the 10th-percentile delta**
  (`sorted[n / 10]`), over a sliding window of the last 256 deltas, refreshed
  every 32 deltas. Nothing is counted until 16 deltas exist (they are then
  counted retroactively); a zero delta is ignored; a delta over 5 s is not
  counted as missing (`longGaps`). This replaces the earlier app rule (plain
  10th-percentile period, 32-delta warm-up), which sat at the low end of the
  jitter and so differed from the firmware's nominal period (the firmware's
  own write-up quotes 4.98 ms for the missing percentages). The reason for
  following the firmware: the two numbers can then be compared directly. The
  app resets its window on a timer discontinuity (the firmware resets on a
  Classic reconnect); that is the one deliberate difference. Same limit as
  the firmware: perfectly uniform loss looks like a slower controller. The
  count is shown next to the sequence-gap count, which is unchanged: sequence
  gaps only see reports lost after the ESP32 numbered them, the tick count
  also sees reports lost on the controller link. The nominal period in use is
  shown per hand on the debug screen. Like the rest of this section, the
  counter has not been compared against a live bridge.
- `tick/clock` (controller ticks at 100 ns over ESP32 `rx_time_us`) is shown as
  a check of the unverified 100 ns unit; about 1.0 if it is right.

### Gyro bias and filter

- Bias is the mean gyro over the first 1.0 s (sum of tick `dt`) that looks
  stationary: gyro std below 0.05 rad/s per axis, mean below 0.25 rad/s,
  accel-magnitude std below 0.25 m/s^2. Otherwise the window restarts. Until
  it completes the gyro is used uncorrected. The thresholds are guesses from
  the firmware's "about 0.016 rad/s" noise figure, not tuned.
- "Recalibrate gyro bias" restarts the search for the selected hand.
- Madgwick (default) or Mahony from `packages/wmr_fusion`; Mahony runs with
  `ki = 0` because the bias is estimated here.
- No magnetometer: **yaw drifts**. "Reset orientation" zeroes the heading of
  the fused filter (`resetYaw`).

### Stick centre

**Not verified on hardware.** `StickNormalizer` (`packages/wmr_core/lib/domain/stick_centre.dart`,
one per hand inside `HandPipeline`) turns the raw `stick` i16 pair into -1..1.
A stick can rest off-centre; the only figure we have is one user-reported
measurement (RIGHT y about 0.148 of full scale), not a property established
for the hardware in general.

- **Learned centre.** With learning on, a sample is a rest candidate when the
  stick is within 0.25 of full scale of zero and the controller is not being
  used otherwise: no button bit set, trigger 0, trackpad 0, and bias-corrected
  gyro magnitude at most 0.3 rad/s (a guess). If the stick then stays within
  0.02 of where the candidate began for 1.0 s of tick time, the mean of that
  stretch becomes the centre. A step above 100 ms or a stream restart drops
  the candidate. The stick held still and slightly deflected inside the window
  for a second is therefore taken as rest; use "Re-centre stick" or switch
  learning off if that is wrong.
- **Output.** Centre subtracted, each half-axis rescaled so the end stop still
  reaches +-1, clamped, then a radial dead zone (default 0.05, debug settings
  slider 0 to 0.3) rescaled so the zone edge is 0 and full deflection is 1.
- **Debug UI.** The learned or set centre and the normalized output are shown
  per hand; "Re-centre stick" takes the current reading of the selected hand
  as centre; a switch turns learning off.

## FF14 batched stream in the app

**Run on hardware, user-reported:** FF14 at MTU 517 is the stream of the
recorded round-trip runs ([STATUS.md](STATUS.md), [LATENCY.md](LATENCY.md)).
Spec: WMR_Bridge docs/PROTOCOL.md, "Batched decoded stream, FF14".
One notification is `version` = 2, `count`, then `count` unchanged FF12
version 1 records (oldest first, both hands mixed), length exactly
`2 + 56 x count`.

- **Parsing.** `parseDecodedBatch` checks the header like `wmr_batch_parse`
  (too short, version not 2, count 0 or above 9, length not `2 + 56 x count`)
  and then parses each record with `parseDecodedRecord`. A rejected batch
  counts in `DecodedStats.batchErrors` and nothing from it is fused. A bad
  record inside a good batch counts as a record error (length / version /
  hand) and the other records of that batch are still used.
- **Same pipeline.** Each record goes through exactly the FF12 path: per-hand
  sequence gaps, tick timing, fusion. Every record of a batch carries the
  batch's phone arrival time; `dt` comes from `device_ticks` and the jitter
  diagnostics from `rx_time_us`, so batching does not change the time step.
  The phone-side `rate` is computed from arrival times and is lumpier on FF14.
- **Exclusion.** FF11, FF12 and FF14 share the one-stream rule: switching
  writes `0x0000` to whichever is enabled before enabling the new one, in all
  six orders (`test/ble/stream_mode_transport_test.dart`). ATT `0x80` is
  reported as for FF12.
- **MTU.** FF14 needs at least 61 (FF12 needs 59), so `mtuTooSmall` fires at
  59 and 60 on FF14 only. The app requests MTU 517, which allows up to 9
  records per batch (247 will allow 4). The 2026-10-22 round-trip run recorded MTU 517 (user-reported).
- **Stats.** `DecodedStats` adds `batches`, `batchRecords`, `batchMean`,
  `batchMax` and `batchErrors`; the debug panel shows them as
  `FF14 batches  mean  max  rejected` while FF14 is active.
- **Fake bridge.** `FakeWmrBridge` sends FF14 with the firmware's flush rule:
  a full batch for `attMtu` at once, otherwise when the oldest queued record
  has waited `batchHold` (default 15 ms, the bridge's default hold).

## Axis mapping

FF12 carries gyro and accel in the controller's raw sensor axes:
`src/wmr_decode.c` applies no remapping, and the firmware docs say the axis
directions and signs of those axes are unverified. The 3D view is X right, Y
up, Z toward the viewer.

**Default** (`AxisMapping.defaultMapping`, `packages/wmr_core/lib/domain/axis_mapping.dart`):

| View axis | Sensor axis |
| --- | --- |
| X | - sensor Y |
| Y | + sensor X |
| Z | + sensor Z |

Evidence: raw-frame captures analysed with `analyze_capture.py`, as reported
for this task. That analysis decodes the same words the firmware puts in FF12,
so the same mapping is used here; this was not re-derived, and the captures
themselves are not in this repo. The sign of the **vertical axis** (view Y =
+ sensor X) is the one the twist test left unverified; the gravity check (a
stationary controller held upright reads + 1 g on view Y) is the other thing
that will settle it. It is a proper rotation (determinant + 1).

Toggles (debug settings panel, applied from the next sample, no rebuild):

- **Flip view axis X/Y/Z**: negates that view axis for both gyro and accel.
  One or three flips make the frame left-handed, so gyro and accel then
  contradict each other; use it when an axis is wrong in both.
- **Flip rotation sense (gyro only) X/Y/Z**: negates that axis for the gyro
  only; use it when only the direction of a rotation is backwards.
- "Reset to default table".

The filter works in a z-up frame; `viewToFilter` maps view (X, Y, Z) to
(X, - Z, Y) and `filterToViewOrientation` conjugates the result back.

## Open questions

1. **Axis directions and signs** of the FF12 sensor axes, and the vertical
   sign in particular: unverified (see above and the firmware's DECODING.md).
2. **Tick unit** (100 ns): confirmed on two WMR controllers, user-reported
   (STATUS). `tick/clock` on the debug screen shows it per hand. On a Pi
   bridge the ratio compares against a user-space clock and is noisier.
3. **Does `device_ticks` restart when a controller reconnects?** Unknown. The
   app uses the spec's `rx_time_us` comparison to catch it; whether 100 ms is
   the right tolerance on a link that loses half the reports is untested.
4. **Gyro scale** (`1e-5` rad/s per count) is unconfirmed in a real rotation.
5. **How `universal_ble` reports ATT `0x80`** (see above).
6. **The `CALIBRATED` flag.** 0 for WMR; the ESP32 sets it for a Switch
   record decoded with factory calibration, and WMR_Bridge #317 (proposed, not
   merged at the time of writing) sets it for a PSVR2 record decoded with a
   valid Feature `0x05` calibration (default PSVR2 scales leave it clear). The
   app counts such records (`calibratedFlagged`), skips its own FF13 calibration
   for them (`HandPipeline.add`) and still applies the axis table, which is
   unverified for a Switch controller or PSVR2 controller.
7. **Bandwidth.** Both hands at about 360 notifications/s on one connection is
   a firmware bench item; the app will show whatever arrives (`rate`).
8. **Period regularity** for the missing-report count (see "Timing").
9. The task brief called the firmware PR unmerged; PR 5 was merged into
   WMR_Bridge `main` while this was written (`a0cba83`). The spec text did not
   change, and it still says nothing has run on hardware.

## FF15 echo in the app

**Run on hardware, user-reported:** two 120 s runs and a stream ladder
([STATUS.md](STATUS.md), [LATENCY.md](LATENCY.md)).
Spec: WMR_Bridge docs/PROTOCOL.md, "Echo, FF15" (merged in #13).
Code: `packages/wmr_core/lib/protocol/echo.dart` (pure Dart, golden bytes from the spec),
`packages/wmr_core/lib/services/echo_client.dart`.

- **Request** is 4 bytes (`version` 1, reserved, `ping_id` u16), written
  *without response*; the **answer** is a 20-byte notification with the
  ping id, the ESP32 `rx_time_us` (same clock as FF12), `turnaround_us` and
  `queue_depth`. An answer of another length or version is dropped and
  counted.
- **Independent of the stream rule.** Enabling FF15 never conflicts with FF11,
  FF12 or FF14, so `EchoClient` subscribes on its own and never touches
  `ControllerService`'s subscription. The transport's exclusion handling only
  covers the three streams.
- **Detection.** The client looks for FF15 in service discovery before it
  subscribes, so an older bridge never gets a CCC write for a characteristic
  it does not have (a failed enable will mark the link failed).
- **One ping at a time**, as the firmware allows (a second is `busy`). No
  answer within 1 s is a timeout. A late answer is counted as stale.
- **Times.** `t1` is stamped just before the write is handed to the transport
  (GATT operations are serialized there, so any wait behind them counts) and
  `t4` is the transport's own stamp of the notification. `rtt = (t4 - t1) -
  turnaround_us`. The clock offset formula is computed per ping and only
  exported, never applied.
- **Fake bridge.** `FakeWmrBridge` answers valid pings while FF15 is
  subscribed (`echoDelay`, `echoTurnaround`, `echoEnabled` to ignore them).
- **Pi bridge.** The Pi answers with the same 20 bytes but `turnaround_us`
  and `queue_depth` are always 0 and `rx_time_us` is a user-space stamp
  (WMR_Bridge docs/PROTOCOL.md, "Echo answer: zero fields"). On a Pi the
  app's `rtt` is therefore `t4 - t1`, a zero turnaround means "not measured",
  and `max_queue_depth` says nothing. Golden bytes for both bridges:
  `packages/wmr_core/test/fixtures/wmr_golden_v1.json`, `ff15_echo`.


## FF17 controller control in the app

**Not verified on hardware; the firmware side has not been run on hardware
either.** Spec: WMR_Bridge `docs/PROTOCOL.md`, "Controller scan and status v2,
FF17" (merged in WMR_Bridge #70, firmware `v0.1.1`). Code:
`packages/wmr_core/lib/protocol/controller_control.dart` (commands, result
codes, 20-byte status parser), `packages/wmr_core/lib/services/controller_control_client.dart`,
and the debug screen's "Controller control" panel.

- **Writes** are 1 byte for `discover` and `forget addresses`, 2 bytes
  (`opcode`, `hand`) for `connect`, `disconnect` and `forget bond`. Success is
  ATT `0x00`; a refusal is ATT `0x80 + result code`. The client catches the
  failure, reads the status once and shows the firmware's own result code
  (`busy`, `noAddress`, `nothingToDo`, `notConnected`, `notEnabled`,
  `invalidParam`) instead of the platform's wording.
- **Status** is 20 bytes: version, per-hand flags (connected, connecting, HID
  descriptor), address source, model (0 WMR, 1 PSVR2, 2 Switch), last 3
  address bytes, discovery state and round, last command and result.
  Subscribed on open, then read once, so no transition between the two is
  lost.
- **Detection.** The client checks service discovery for FF17; an older bridge
  shows "does not expose FF17 (firmware before v0.1.1)" and disables the
  buttons rather than writing to a missing characteristic.
- **Radio contention.** While discovery is active the panel shows "Scanning
  (round N)... the controller stream can stutter". There is no interlock; the
  firmware bounds discovery and only runs it for hands without an address.
- **Guards stay in the firmware.** The panel disables forget while a hand is
  connected or connecting, but the bridge refuses it anyway.
- **Fake bridge.** `FakeWmrBridge` serves FF17, simulates discovery
  (`discoveryDuration`), connect/disconnect and the forget guards, and emits a
  status notification on every change.

## Protocol proposals (specified, not implemented)

Status: **specified, not implemented**, on both sides. The wire text is in
WMR_Bridge `docs/PROTOCOL.md` ("Proposals", merged in PR #238 at `b71cbb0`); this is the app's side of each
item. None of it is in the Dart code today.

| Item | Wire change | What the app will do |
| --- | --- | --- |
| P1 record flags | `flags` bit1 `TICKS_SYNTHETIC`, bit2 `RX_TIME_SYNTHETIC`, bit3 `TICK_RESET`; record stays version 1, 56 bytes | Add the three masks next to `wmrDecodedFlagCalibrated`. `TICK_RESET` starts a new timeline epoch at once; `RX_TIME_SYNTHETIC` records are left out of delay and offset estimation; `TICKS_SYNTHETIC` marks the hand's tick clock as bridge-derived ([TIMELINE.md](TIMELINE.md)). Today the parser keeps the bits and nothing reads them |
| P2 status | FF11 status version 2 (24 bytes) with `boot_id`, per-hand `controller_epoch` and `features`; the epochs mirrored in FF17 bytes 7 and 14; `bootId`/`controllerEpoch`/`features` on the WebSocket | `BridgeStatus.parse` and `ControllerStatusV2.parse` already accept longer values and ignore the reserved bytes. Read the new fields, re-baseline on a `boot_id` change, start a tick epoch on a `controller_epoch` change, and record both as events ([IMU_LOG.md](IMU_LOG.md)) |
| P3 echo version 2 | 28-byte answer with `tx_time_us`, validity flags and `boot_id`, requested with `version` 2 and only when `features` has `ECHO_V2` | Second parser beside `parseEchoAnswer`; `EchoClient` falls back to version 1 on a timeout. `t3 = tx_time_us` when `TX_TIME_VALID` |
| P4 Switch timing | Advancing synthetic `device_ticks` from the bridge, `interval = clamp((rx - prev_rx) / 3, 1 ms, 5 ms)` | `SwitchBurstTimestamps` keeps a supplied spacing already; no change needed for a bridge with `SWITCH_SYNTHETIC_TICKS` |
| P5 Switch blob | 44-byte FF13 blob (version, device type, 24 + 9 + 9 bytes) | Already what `SwitchCalibration.parse` expects; the firmware changes |

Rule for all of them: the spec text lands first, then the bridge, then the
app, and each side keeps working against the other's previous version.

## Pi host bridge: what differs for the app

Wire text: WMR_Bridge `docs/PROTOCOL.md` ("Linux/Pi host bridge differences", merged in PR #238 at `b71cbb0`),
and docs/PI_BRIDGE.md. Summary of what the app must not assume:

- FF16 is a JSON endpoint document, FF13 serves a session document until a
  cursor is written (see "FF16" above).
- `rx_time_us` is a user-space read stamp from Linux `CLOCK_MONOTONIC`.
  Reports read in one burst have almost the same stamp. Sample timing comes
  from `device_ticks`; `rx_time_us` is only a noisy anchor.
- FF15 answers carry zero `turnaround_us` and `queue_depth`.
- Records never have `CALIBRATED` set (the Pi decodes WMR only), and the Pi
  does not read the FF13 calibration block from the controller yet, so a
  calibration read returns `NOT_READ`.
- On the WebSocket the same FF11/FF12/FF14 values arrive as binary messages,
  and `ping`/`pong` replaces FF15. TCP stays unthrottled at `200 Hz` nominal.
- On `hci_uart` and `serial` Pi adapters, BLE `FF14` fallback uses the Option C
  lower-rate profile (WMR_Bridge `docs/PROTOCOL.md`, "Batched stream pacing
  and Option C BLE profile on the Pi"): `50–100 Hz` per hand (`50 Hz` default),
  `MTU <= 247` (at most 4 records per notification), and a `15–30 ms`
  connection interval (the app skips `highPerformance` priority). Because
  `sequence` tracks controller frames, `sequenceGaps` increments by stride on
  decimated BLE `FF14` streams while `TickTimer` (`window = 256`) settles
  `missingFromTicks` to `0` at steady state after the 256-delta rollover.

Test plan for this target: [TEST_PLAN_PI_WMR.md](TEST_PLAN_PI_WMR.md).
