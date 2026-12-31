# Changelog

## Unreleased

- FF13 config windows reject a `total_len` above the firmware's 16384-byte
  `WMR_CFG_MAX_BLOCK` (`ConfigParseError.totalTooLarge`), and `ConfigClient`
  validates the READY first window (offset 0, positive bounded total, and
  `min(total_len, 496)` data bytes) before allocating the blob, returning
  `ConfigReadFailure.inconsistent` on a malformed window.
- PSVR2 parser (`lib/protocol/psvr2.dart`): CRC-32 verification and parsing
  of 79-byte `0x31` input frames, parsing and two-part assembly of Feature
  `0x05` calibration reports, Monado calibration bias/scale math (with the
  zero-span invalid guard), and calibrated or default decode into
  `DecodedRecord` with `CALIBRATED` set only for a valid calibration. Default
  fallback scales are firmware constants, not Monado definitions.
  `Psvr2TickTracker` unwraps the 32-bit IMU tick counter per controller and
  converts at exact 10/3 `device_ticks` per IMU tick (`ticks * 1000 / 3` ns,
  Monado `IMU_TICKS_TO_NS`), reset on reconnect. Host-tested only; not wired
  into the app pipeline.
- `wmrMaxFrame` raised from 64 to 80 (the protocol maximum) so 79-byte PSVR2
  frames are accepted by `WmrReassembler`.

## 0.3.0

- Version aligned with the v0.3.0 release; `wmr_fusion` constraint raised to `^0.3.0`.

## 0.2.2

- `ControllerService` reads FF16 once per bridge after connect and publishes the firmware version and feature matrix on `BridgeLinkSnapshot.protocol`, `ControllerService.protocolFor` and `ControllerService.protocolChanges`. A missing or failed FF16 read is an older-firmware status, not an error. `BridgeLinkSnapshot.protocolUnavailable` separates a read still in flight from discovery that failed and will produce no protocol.
- `WmrBridgeFeatures.controllerControl` reports the FF17 controller-control characteristic (`wmrBridgeControllerCharUuid`, WMR_Bridge #70).
- Version aligned with the v0.2.2 release; `wmr_fusion` constraint raised to `^0.2.2`. No breaking public API change.

## 0.2.1

- Version aligned with the v0.2.1 release; `wmr_fusion` constraint raised to `^0.2.1`. No breaking public API change.

## 0.2.0

- FF17 controller control: `ControllerCommand`, `ControllerResult`,
  `ControllerStatusV2` and `encodeControllerCommand` in
  `protocol/controller_control.dart`, plus `ControllerControlClient`
  (`isSupported`, `readStatus`, `statusStream`, `send`).
- `FakeWmrBridge` serves FF17 and simulates discovery, connect/disconnect and
  the forget guards.

## 0.1.0

- Initial extraction of the pure-Dart protocol, domain, and service pipeline for the WMR Bridge.
- Protocol decoders and encoders:
  - GATT characteristic UUID definitions for the WMR Bridge service.
  - FF11 raw controller report framing and fragmentation reassembly (`WmrFragmentReassembler`).
  - FF12 decoded single-record stream parsing (`DecodedReportRecord`).
  - FF14 batched decoded record stream parsing (`DecodedBatchRecord`).
  - Bridge status characteristic parsing (16-byte state payload).
  - FF13 configuration block cursor reads and window unpacking with CRC-32 verification.
  - FF15 echo/ping client and round-trip latency tracking.
  - FF16 bridge firmware version characteristic (`wmrBridgeVersionCharUuid`), parser, and GATT feature matrix (`WmrBridgeFeatures` / `WmrBridgeFeature`, `WmrProtocolVersion`).
- Domain pipeline:
  - Multi-bridge and dual-hand management (`ControllerService`, `HandPipeline`).
  - Orientation estimation integrating `wmr_fusion` filters with axis mapping and gyro bias compensation.
  - Dual-controller gamepad mapping (`GamepadMapper`) translating WMR controller inputs to standard gamepad states.
  - Dynamic stick rest-centre learning and compensation (`StickCentreEstimator`).
  - Decoded stream statistics, sequence loss counters, and rolling loss window tracking.
- BLE transport abstraction:
  - Framework-agnostic `BleTransport` interface.
  - In-memory `FakeTransport` and firmware-accurate `FakeWmrBridge` test fixtures (including FF16 support).
- Diagnostics and recording services:
  - Controller frame capture recording (`CaptureRecorder`) in Python-compatible format.
  - Latency run recording (`LatencyRecorder`).
  - Gamepad and stick settings persistence stores.
