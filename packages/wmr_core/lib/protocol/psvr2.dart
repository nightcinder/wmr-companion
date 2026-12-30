/// Sony PSVR2 Sense `0x31` input reports, CRC-32 and Feature `0x05`
/// calibration.
///
/// Mirrors WMR_Bridge `src/wmr_psvr2.{h,c}` and the PSVR2 half of
/// `src/wmr_decoded.c`. Protocol facts come from Monado's `pssense` driver:
///
/// - `src/xrt/drivers/pssense/pssense_protocol.h`:
///   `INPUT_REPORT_ID_BLUETOOTH 0x31`,
///   `INPUT_REPORT_CRC32_SEED 0xa1`, `INPUT_REPORT_BLUETOOTH_LENGTH 78`,
///   `FEATURE_REPORT_CRC32_SEED 0xa3`, `FEATURE_REPORT_LENGTH 64`,
///   `CALIBRATION_DATA_FEATURE_REPORT_ID 0x05`,
///   `CALIBRATION_DATA_PART_ID_1 0`, `CALIBRATION_DATA_PART_ID_2 0x81`,
///   `CALIBRATION_DATA_LENGTH 116`, `struct pssense_bluetooth_input_report`,
///   `struct pssense_feature_report`, `struct pssense_calibration_data`.
/// - `src/xrt/drivers/pssense/pssense_driver.c`:
///   `pssense_handle_read` (input CRC and per-device IMU tick accumulation),
///   `pssense_get_calibration_data` (feature CRC and two-part read),
///   `parse_pssense_calibration` (gyro/accel bias and scale), and
///   `IMU_TICKS_TO_NS` (`ticks * 1000 / 3` ns).
///
/// The fallback gyro/accel scales below are firmware constants matching
/// WMR_Bridge's decoder fallback; the linked Monado files do not define
/// `PSSENSE_GYRO_SCALE_DEG` or `PSSENSE_ACCEL_SCALE`.
///
/// The bridge captures a PSVR2 frame with the HID handshake byte in front:
/// `frame[0] = 0xa1`, `frame[1] = 0x31`, 77 payload bytes (79 total). Monado's
/// 78-byte Bluetooth report is the report ID plus those 77 bytes. Nothing here
/// has run on a PSVR2 controller.
library;

import 'dart:math' as math;
import 'dart:typed_data';

import 'decoded_record.dart';
import 'wmr_fragment.dart';

/// HID DATA transaction header at `frame[0]` of a bridge-captured frame.
const int psvr2HidHeader = 0xa1;

/// PSVR2 Bluetooth input report ID (`INPUT_REPORT_ID_BLUETOOTH`).
const int psvr2InputReportId = 0x31;

/// Bridge frame length: `0xa1` + 78-byte Monado Bluetooth report.
const int psvr2InputFrameLength = 79;

/// Reflected IEEE 802.3 polynomial used by Monado's `crc32_le`.
const int psvr2Crc32Polynomial = 0xedb88320;

/// Input CRC seed (`INPUT_REPORT_CRC32_SEED`).
const int psvr2InputCrcSeed = 0xa1;

/// Feature report CRC seed (`FEATURE_REPORT_CRC32_SEED`).
const int psvr2FeatureCrcSeed = 0xa3;

/// Feature `0x05` report ID (`CALIBRATION_DATA_FEATURE_REPORT_ID`).
const int psvr2CalibrationFeatureId = 0x05;

/// Feature report length (`FEATURE_REPORT_LENGTH`).
const int psvr2FeatureReportLength = 64;

/// Calibration part IDs (`CALIBRATION_DATA_PART_ID_1/2`).
const int psvr2CalibrationPartId1 = 0x00;
const int psvr2CalibrationPartId2 = 0x81;

/// Data bytes per Feature `0x05` report (`CALIBRATION_DATA_LENGTH / 2`).
const int psvr2CalibrationChunkLength = 58;

/// Assembled calibration block length (`CALIBRATION_DATA_LENGTH`).
const int psvr2CalibrationDataLength = 116;

/// Offsets into `struct pssense_calibration_data` (all little-endian int16).
const int psvr2CalOffsetAccelPlusX = 0x00;
const int psvr2CalOffsetAccelMinusX = 0x06;
const int psvr2CalOffsetAccelPlusY = 0x0e;
const int psvr2CalOffsetAccelMinusY = 0x14;
const int psvr2CalOffsetAccelPlusZ = 0x1c;
const int psvr2CalOffsetAccelMinusZ = 0x22;
const int psvr2CalOffsetGyroBiasX = 0x24;
const int psvr2CalOffsetGyroBiasY = 0x26;
const int psvr2CalOffsetGyroBiasZ = 0x28;
const int psvr2CalOffsetGyroPlusX = 0x2a;
const int psvr2CalOffsetGyroMinusX = 0x30;
const int psvr2CalOffsetGyroPlusY = 0x38;
const int psvr2CalOffsetGyroMinusY = 0x3e;
const int psvr2CalOffsetGyroPlusZ = 0x46;
const int psvr2CalOffsetGyroMinusZ = 0x4c;
const int psvr2CalOffsetGyroSpeedRef1 = 0x4e;
const int psvr2CalOffsetGyroSpeedRef2 = 0x50;

// Offsets into the bridge's 79-byte frame (Monado's report offsets + 1 for
// the captured HID header). See `struct pssense_input_report_common`.
const int psvr2OffsetStickX = 3;
const int psvr2OffsetStickY = 4;
const int psvr2OffsetTrigger = 5;
const int psvr2OffsetButtons = 10;
const int psvr2OffsetGyro = 18;
const int psvr2OffsetAccel = 24;
const int psvr2OffsetImuTicks = 30;
const int psvr2OffsetTemperature = 34;
const int psvr2OffsetBattery = 44;

/// Firmware fallback gyro scale: 180/1024 degrees per count as rad/s.
const double psvr2DefaultGyroScale = math.pi / 1024.0;

/// Firmware fallback accel scale: +-32768 counts covers +-8 g.
const double psvr2DefaultAccelScale = 9.80665 / 4096.0;

/// Monado `IMU_TICKS_TO_NS(ticks) = ticks * 1000 / 3` nanoseconds.
const int psvr2ImuTickToNanosecondsNumerator = 1000;
const int psvr2ImuTickToNanosecondsDenominator = 3;

/// `device_ticks` are 100 ns, so one IMU tick is 10/3 device ticks.
const int psvr2DeviceTicksPerImuTickNumerator = 10;
const int psvr2DeviceTicksPerImuTickDenominator = 3;

final Uint8List _inputSeedByte = Uint8List.fromList([psvr2InputCrcSeed]);
final Uint8List _featureSeedByte = Uint8List.fromList([psvr2FeatureCrcSeed]);

/// Monado-compatible chained CRC-32 over `data[start:end]`.
///
/// Starts and ends with the same XOR as `crc32_le`: callers start with 0 and
/// may chain calls by passing the previous result as [crc].
int psvr2Crc32(int crc, Uint8List data, {int start = 0, int? end}) {
  final stop = end ?? data.length;
  var c = (crc ^ 0xffffffff) & 0xffffffff;
  for (var i = start; i < stop; i++) {
    c ^= data[i];
    for (var bit = 0; bit < 8; bit++) {
      if ((c & 1) != 0) {
        c = ((c >> 1) ^ psvr2Crc32Polynomial) & 0xffffffff;
      } else {
        c >>= 1;
      }
    }
  }
  return (c ^ 0xffffffff) & 0xffffffff;
}

int _getUint16Le(Uint8List data, int offset) =>
    data[offset] | (data[offset + 1] << 8);

int _getInt16Le(Uint8List data, int offset) =>
    _getUint16Le(data, offset).toSigned(16);

int _getUint32Le(Uint8List data, int offset) =>
    data[offset] |
    (data[offset + 1] << 8) |
    (data[offset + 2] << 16) |
    (data[offset + 3] << 24);

void _setUint32Le(Uint8List data, int offset, int value) {
  data[offset] = value & 0xff;
  data[offset + 1] = (value >> 8) & 0xff;
  data[offset + 2] = (value >> 16) & 0xff;
  data[offset + 3] = (value >> 24) & 0xff;
}

/// True when [frame] is an exact 79-byte `a1 31` frame whose trailing CRC-32
/// matches Monado's `pssense_handle_read`.
///
/// Monado seeds with `0xa1`, feeds the 74 report bytes before the trailing
/// little-endian CRC, and compares with the stored CRC. In the bridge frame
/// that is the seed plus `frame[1..74]` (the 74 bytes before the CRC at
/// `frame[75..78]`).
bool psvr2InputCrcOk(Uint8List frame) {
  if (frame.length != psvr2InputFrameLength) return false;
  if (frame[0] != psvr2HidHeader || frame[1] != psvr2InputReportId) {
    return false;
  }
  var crc = psvr2Crc32(0, _inputSeedByte);
  crc = psvr2Crc32(crc, frame, start: 1, end: 75);
  return crc == _getUint32Le(frame, 75);
}

/// True when [report] is a 64-byte Feature `0x05` report with a valid CRC-32.
///
/// Monado seeds with `0xa3`, feeds the 60 bytes before the trailing CRC and
/// compares with bytes 60..63. The part ID is checked by
/// [Psvr2FeatureReport.parse], not here.
bool psvr2FeatureCrcOk(Uint8List report) {
  if (report.length != psvr2FeatureReportLength) return false;
  if (report[0] != psvr2CalibrationFeatureId) return false;
  var crc = psvr2Crc32(0, _featureSeedByte);
  crc = psvr2Crc32(crc, report, start: 0, end: 60);
  return crc == _getUint32Le(report, 60);
}

/// One CRC-checked Feature `0x05` report: its part ID and 58 calibration bytes.
class Psvr2FeatureReport {
  const Psvr2FeatureReport({required this.partId, required this.data});

  final int partId;
  final Uint8List data;

  /// Parses [bytes] as a 64-byte Feature `0x05` report with a valid CRC-32.
  /// The part ID is not restricted here; [Psvr2CalibrationAssembler] accepts
  /// only `0` and `0x81`.
  static Psvr2FeatureReport? parse(Uint8List bytes) {
    if (!psvr2FeatureCrcOk(bytes)) return null;
    return Psvr2FeatureReport(
      partId: bytes[1],
      data: Uint8List.fromList(
        bytes.sublist(2, 2 + psvr2CalibrationChunkLength),
      ),
    );
  }
}

/// Parsed gyro/accel bias and scale from the 116-byte Feature `0x05`
/// calibration block.
///
/// Formulas follow Monado's `parse_pssense_calibration`:
///
/// - gyro reference rate = `(ref1 + ref2) * 0.5 * pi / 180` rad/s, falling
///   back to `3 * pi` rad/s when not positive;
/// - gyro span per axis = `(|plus - bias| + |minus - bias|) / 2`,
///   `gyro_scale = rad_per_sec_ref / span`;
/// - `accel_bias = (plus + minus) / 2`,
///   `accel_scale = (1 / (plus - bias)) * 9.80665`;
/// - decoded gyro = `(raw - gyro_bias) * gyro_scale`, decoded accel =
///   `(raw - accel_bias) * accel_scale`.
///
/// A zero or non-finite span marks the whole block unusable ([parse] returns
/// null), the bridge's guard against producing infinite or NaN scales.
class Psvr2Calibration {
  const Psvr2Calibration({
    required this.gyroBias,
    required this.gyroScale,
    required this.accelBias,
    required this.accelScale,
  });

  final List<int> gyroBias;
  final List<double> gyroScale;
  final List<double> accelBias;
  final List<double> accelScale;

  /// Parses the assembled 116-byte `struct pssense_calibration_data`, or
  /// returns null when [data] has the wrong length or a scale cannot be
  /// computed.
  static Psvr2Calibration? parse(Uint8List data) {
    if (data.length != psvr2CalibrationDataLength) return null;
    final ref1 = _getInt16Le(data, psvr2CalOffsetGyroSpeedRef1);
    final ref2 = _getInt16Le(data, psvr2CalOffsetGyroSpeedRef2);
    var radPerSecRef = (ref1 + ref2) * 0.5 * (math.pi / 180.0);
    if (!(radPerSecRef > 0.0)) radPerSecRef = math.pi * 3.0;

    const gyroBiasOffsets = [
      psvr2CalOffsetGyroBiasX,
      psvr2CalOffsetGyroBiasY,
      psvr2CalOffsetGyroBiasZ,
    ];
    const gyroPlusOffsets = [
      psvr2CalOffsetGyroPlusX,
      psvr2CalOffsetGyroPlusY,
      psvr2CalOffsetGyroPlusZ,
    ];
    const gyroMinusOffsets = [
      psvr2CalOffsetGyroMinusX,
      psvr2CalOffsetGyroMinusY,
      psvr2CalOffsetGyroMinusZ,
    ];
    const accelPlusOffsets = [
      psvr2CalOffsetAccelPlusX,
      psvr2CalOffsetAccelPlusY,
      psvr2CalOffsetAccelPlusZ,
    ];
    const accelMinusOffsets = [
      psvr2CalOffsetAccelMinusX,
      psvr2CalOffsetAccelMinusY,
      psvr2CalOffsetAccelMinusZ,
    ];

    final gyroBias = <int>[];
    final gyroScale = <double>[];
    final accelBias = <double>[];
    final accelScale = <double>[];
    for (var axis = 0; axis < 3; axis++) {
      final bias = _getInt16Le(data, gyroBiasOffsets[axis]);
      final plus = _getInt16Le(data, gyroPlusOffsets[axis]);
      final minus = _getInt16Le(data, gyroMinusOffsets[axis]);
      final span = ((plus - bias).abs() + (minus - bias).abs()) / 2.0;
      if (!(span > 0.0) || !span.isFinite) return null;
      gyroBias.add(bias);
      gyroScale.add(radPerSecRef / span);

      final accelPlus = _getInt16Le(data, accelPlusOffsets[axis]);
      final accelMinus = _getInt16Le(data, accelMinusOffsets[axis]);
      final accelBiasValue = (accelPlus + accelMinus) / 2.0;
      final oneG = accelPlus - accelBiasValue;
      if (oneG == 0.0 || !oneG.isFinite) return null;
      accelBias.add(accelBiasValue);
      accelScale.add((1.0 / oneG) * 9.80665);
    }
    if (gyroScale.any((s) => !s.isFinite) ||
        accelScale.any((s) => !s.isFinite)) {
      return null;
    }
    return Psvr2Calibration(
      gyroBias: gyroBias,
      gyroScale: gyroScale,
      accelBias: accelBias,
      accelScale: accelScale,
    );
  }
}

enum Psvr2CalibrationStatus {
  /// Wrong length, report ID, CRC or part ID.
  invalid,

  /// A valid part was stored; the other part is still needed.
  stored,

  /// Both parts are stored. Check [Psvr2CalibrationAssembler.calibration] for
  /// a parsed calibration; null means the block had an unusable scale.
  complete,
}

/// Collects the two Feature `0x05` calibration reports in either order,
/// mirroring `wmr_psvr2_calibration_chunk`.
class Psvr2CalibrationAssembler {
  final Uint8List _data = Uint8List(psvr2CalibrationDataLength);
  int _parts = 0;
  Psvr2Calibration? _calibration;

  /// The latest parsed calibration, or null before completion or for an
  /// unusable block. Reset by [reset].
  Psvr2Calibration? get calibration => _calibration;

  Psvr2CalibrationStatus addReport(Uint8List bytes) {
    final report = Psvr2FeatureReport.parse(bytes);
    if (report == null) return Psvr2CalibrationStatus.invalid;
    final int offset;
    final int bit;
    if (report.partId == psvr2CalibrationPartId1) {
      offset = 0;
      bit = 1;
    } else if (report.partId == psvr2CalibrationPartId2) {
      offset = psvr2CalibrationChunkLength;
      bit = 2;
    } else {
      return Psvr2CalibrationStatus.invalid;
    }
    _data.setRange(offset, offset + psvr2CalibrationChunkLength, report.data);
    _parts |= bit;
    if (_parts != 3) return Psvr2CalibrationStatus.stored;
    _calibration = Psvr2Calibration.parse(_data);
    _parts = 0;
    return Psvr2CalibrationStatus.complete;
  }

  void reset() {
    _data.fillRange(0, _data.length, 0);
    _parts = 0;
    _calibration = null;
  }
}

/// Per-controller unwrapping of the 32-bit PSVR2 IMU tick counter.
///
/// Monado converts ticks with `IMU_TICKS_TO_NS(ticks) = ticks * 1000 / 3` ns
/// and accumulates the unsigned 32-bit delta per device. `device_ticks` use
/// 100 ns units, so the conversion is exactly 10/3 device ticks per IMU tick.
/// Keep one tracker per controller and call [reset] when that controller
/// connects or reconnects; sharing one across hands, or converting a single
/// wrapped sample statelessly, jumps across the 2^32 wrap.
class Psvr2TickTracker {
  int _lastImuTicks = 0;
  int _totalImuTicks = 0;

  /// Feeds one raw 32-bit [imuTicks] reading and returns the controller's
  /// accumulated `device_ticks`, truncated to 32 bits like FF12.
  int deviceTicksFor(int imuTicks) {
    final raw = imuTicks & 0xffffffff;
    final delta = (raw - _lastImuTicks) & 0xffffffff;
    _lastImuTicks = raw;
    _totalImuTicks += delta;
    return ((_totalImuTicks * psvr2DeviceTicksPerImuTickNumerator) ~/
            psvr2DeviceTicksPerImuTickDenominator) &
        0xffffffff;
  }

  /// Clears the accumulator for a new connection.
  void reset() {
    _lastImuTicks = 0;
    _totalImuTicks = 0;
  }
}

/// Parsed raw fields of one PSVR2 `0x31` input frame.
class Psvr2InputReport {
  const Psvr2InputReport({
    required this.stickX,
    required this.stickY,
    required this.trigger,
    required this.buttons0,
    required this.buttons1,
    required this.buttons2,
    required this.gyroRaw,
    required this.accelRaw,
    required this.imuTicks,
    required this.temperatureRaw,
    required this.battery,
  });

  final int stickX;
  final int stickY;
  final int trigger;
  final int buttons0;
  final int buttons1;
  final int buttons2;
  final List<int> gyroRaw;
  final List<int> accelRaw;
  final int imuTicks;
  final int temperatureRaw;
  final int battery;

  /// Parses [frame] as a 79-byte `a1 31` frame with a valid CRC-32, or
  /// returns null for a malformed frame.
  static Psvr2InputReport? parse(Uint8List frame) {
    if (!psvr2InputCrcOk(frame)) return null;
    return Psvr2InputReport(
      stickX: frame[psvr2OffsetStickX],
      stickY: frame[psvr2OffsetStickY],
      trigger: frame[psvr2OffsetTrigger],
      buttons0: frame[psvr2OffsetButtons],
      buttons1: frame[psvr2OffsetButtons + 1],
      buttons2: frame[psvr2OffsetButtons + 2],
      gyroRaw: [
        for (var i = 0; i < 3; i++) _getInt16Le(frame, psvr2OffsetGyro + 2 * i),
      ],
      accelRaw: [
        for (var i = 0; i < 3; i++)
          _getInt16Le(frame, psvr2OffsetAccel + 2 * i),
      ],
      imuTicks: _getUint32Le(frame, psvr2OffsetImuTicks),
      temperatureRaw: frame[psvr2OffsetTemperature],
      battery: frame[psvr2OffsetBattery],
    );
  }

  /// Decodes this sample like `wmr_decoded_from_psvr2_frame`.
  ///
  /// When [calibration] is supplied and came from a valid Feature `0x05`
  /// block, gyro and accel use `(raw - bias) * scale` and the record's
  /// `CALIBRATED` flag is set. Otherwise the firmware default scales are used
  /// and the flag is clear. [tickTracker] must be the per-controller tracker:
  /// it unwraps [imuTicks] and converts at 10/3 `device_ticks` per IMU tick.
  /// Only PS, Share/Options, L1/R1 and L3/R3 map to the WMR button bits; face
  /// buttons and capacitive touches are not represented by the FF12 button
  /// byte.
  DecodedRecord toDecodedRecord({
    required int hand,
    required int sequence,
    required int rxTimeUs,
    required Psvr2TickTracker tickTracker,
    Psvr2Calibration? calibration,
  }) {
    final calibrated = calibration != null;
    final gyro = <double>[];
    final accel = <double>[];
    for (var i = 0; i < 3; i++) {
      if (calibrated) {
        gyro.add(
          (gyroRaw[i] - calibration.gyroBias[i]) * calibration.gyroScale[i],
        );
        accel.add(
          (accelRaw[i] - calibration.accelBias[i]) * calibration.accelScale[i],
        );
      } else {
        gyro.add(gyroRaw[i] * psvr2DefaultGyroScale);
        accel.add(accelRaw[i] * psvr2DefaultAccelScale);
      }
    }

    var buttons = 0;
    if ((buttons1 & 0x10) != 0) buttons |= wmrBtnHome; // PS
    if ((buttons1 & 0x03) != 0) buttons |= wmrBtnMenu; // Share/Options
    if ((buttons0 & (hand == wmrHandLeft ? 0x10 : 0x20)) != 0) {
      buttons |= wmrBtnSqueeze; // L1/R1 grip
    }
    if ((buttons1 & (hand == wmrHandLeft ? 0x04 : 0x08)) != 0) {
      buttons |= wmrBtnThumbstickClick; // L3/R3
    }

    final deviceTicks = tickTracker.deviceTicksFor(imuTicks);
    return DecodedRecord(
      hand: hand,
      flags: calibrated ? wmrDecodedFlagCalibrated : 0,
      buttons: buttons,
      sequence: sequence,
      rxTimeUs: rxTimeUs,
      deviceTicks: deviceTicks,
      gyro: gyro,
      accel: accel,
      temperatureRaw: temperatureRaw,
      stick: [_toQ15((stickX - 128) / 128.0), _toQ15((128 - stickY) / 128.0)],
      trigger: trigger,
      battery: battery,
    );
  }
}

int _toQ15(double v) {
  var clamped = v;
  if (clamped > 1.0) clamped = 1.0;
  if (clamped < -1.0) clamped = -1.0;
  final scaled = clamped * 32767.0;
  return (scaled >= 0 ? scaled + 0.5 : scaled - 0.5).truncate();
}

enum Psvr2FrameError { wrongLength, badHeader, badHand, badCrc }

class Psvr2FrameResult {
  const Psvr2FrameResult.ok(DecodedRecord this.record) : error = null;
  const Psvr2FrameResult.error(Psvr2FrameError this.error) : record = null;

  final DecodedRecord? record;
  final Psvr2FrameError? error;
}

/// Checks and decodes one bridge-captured PSVR2 `0x31` frame, with optional
/// Feature `0x05` calibration. Rejects a wrong hand, length, header, report
/// ID or CRC-32 before touching [tickTracker]; pass the tracker for that
/// controller and reset it on reconnect.
Psvr2FrameResult parsePsvr2Frame(
  Uint8List frame, {
  required int hand,
  required int sequence,
  required int rxTimeUs,
  required Psvr2TickTracker tickTracker,
  Psvr2Calibration? calibration,
}) {
  if (hand >= wmrNumControllers || hand < 0) {
    return const Psvr2FrameResult.error(Psvr2FrameError.badHand);
  }
  if (frame.length != psvr2InputFrameLength) {
    return const Psvr2FrameResult.error(Psvr2FrameError.wrongLength);
  }
  if (frame[0] != psvr2HidHeader || frame[1] != psvr2InputReportId) {
    return const Psvr2FrameResult.error(Psvr2FrameError.badHeader);
  }
  if (!psvr2InputCrcOk(frame)) {
    return const Psvr2FrameResult.error(Psvr2FrameError.badCrc);
  }
  final report = Psvr2InputReport.parse(frame)!;
  return Psvr2FrameResult.ok(
    report.toDecodedRecord(
      hand: hand,
      sequence: sequence,
      rxTimeUs: rxTimeUs,
      tickTracker: tickTracker,
      calibration: calibration,
    ),
  );
}

/// Sets the trailing CRC-32 of a 79-byte PSVR2 frame as the bridge's
/// `wmr_psvr2_input_crc_ok` expects. For tests and synthetic frames only.
void psvr2SealInputCrc(Uint8List frame) {
  var crc = psvr2Crc32(0, _inputSeedByte);
  crc = psvr2Crc32(crc, frame, start: 1, end: 75);
  _setUint32Le(frame, 75, crc);
}

/// Sets the trailing CRC-32 of a 64-byte Feature `0x05` report. For tests and
/// synthetic reports only.
void psvr2SealFeatureCrc(Uint8List report) {
  var crc = psvr2Crc32(0, _featureSeedByte);
  crc = psvr2Crc32(crc, report, start: 0, end: 60);
  _setUint32Le(report, 60, crc);
}
