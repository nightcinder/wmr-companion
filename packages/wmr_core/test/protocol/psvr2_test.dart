import 'dart:math' as math;
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:wmr_core/protocol/decoded_record.dart';
import 'package:wmr_core/protocol/psvr2.dart';
import 'package:wmr_core/protocol/wmr_fragment.dart';

/// Synthetic 79-byte `0x31` frame generated to match `build_input` in
/// WMR_Bridge `tests/test_psvr2.c`, with its CRC sealed: stick (+0.5, +0.5),
/// trigger 200, L1 + PS + Share + L3, gyro 210/480/1030, accel
/// 4196/-4096/2048, 1000 ticks, temperature 42, battery 0x65. CRC is
/// 0xe4dea53f. It was built in the test, not captured from a controller.
final Uint8List goldenFrame = Uint8List.fromList(const [
  0xa1,
  0x31,
  0x01,
  0xc0,
  0x40,
  0xc8,
  0x00,
  0x00,
  0x00,
  0x00,
  0x10,
  0x15,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0xd2,
  0x00,
  0xe0,
  0x01,
  0x06,
  0x04,
  0x64,
  0x10,
  0x00,
  0xf0,
  0x00,
  0x08,
  0xe8,
  0x03,
  0x00,
  0x00,
  0x2a,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x65,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x3f,
  0xa5,
  0xde,
  0xe4,
]);

/// Feature `0x05` part 0 from the same calibration block; CRC is 0xe701307b.
final Uint8List goldenPartZero = Uint8List.fromList(const [
  0x05,
  0x00,
  0x64,
  0x10,
  0x00,
  0x00,
  0x00,
  0x00,
  0x64,
  0xf0,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0xa0,
  0x0f,
  0x00,
  0x00,
  0x00,
  0x00,
  0xa0,
  0xef,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x10,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0xf0,
  0x0a,
  0x00,
  0xec,
  0xff,
  0x1e,
  0x00,
  0x6e,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0xa6,
  0xff,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0xe0,
  0x01,
  0x7b,
  0x30,
  0x01,
  0xe7,
]);

/// Feature `0x05` part 0x81; CRC is 0x2ebc8ff4.
final Uint8List goldenPartHigh = Uint8List.fromList(const [
  0x05,
  0x81,
  0x00,
  0x00,
  0x00,
  0x00,
  0xf8,
  0xfd,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x06,
  0x04,
  0x00,
  0x00,
  0x00,
  0x00,
  0x36,
  0xfc,
  0xb4,
  0x00,
  0xb4,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0xf4,
  0x8f,
  0xbc,
  0x2e,
]);

void putI16(Uint8List data, int offset, int value) =>
    ByteData.sublistView(data).setInt16(offset, value, Endian.little);

void putU32(Uint8List data, int offset, int value) =>
    ByteData.sublistView(data).setUint32(offset, value, Endian.little);

/// Copy of [goldenFrame] with a different raw IMU tick word and a valid CRC.
Uint8List frameWithTicks(int ticks) {
  final frame = Uint8List.fromList(goldenFrame);
  putU32(frame, psvr2OffsetImuTicks, ticks);
  psvr2SealInputCrc(frame);
  return frame;
}

/// 116-byte calibration block matching `build_calibration_data` in
/// `tests/test_psvr2.c`: accel spans 4096 counts, gyro bias 10/-20/30, gyro
/// spans 100/500/1000 counts, gyro reference 180 + 180 deg/s.
Uint8List calibrationBlock() {
  final data = Uint8List(psvr2CalibrationDataLength);
  putI16(data, psvr2CalOffsetAccelPlusX, 4196);
  putI16(data, psvr2CalOffsetAccelMinusX, -3996);
  putI16(data, psvr2CalOffsetAccelPlusY, 4000);
  putI16(data, psvr2CalOffsetAccelMinusY, -4192);
  putI16(data, psvr2CalOffsetAccelPlusZ, 4096);
  putI16(data, psvr2CalOffsetAccelMinusZ, -4096);
  putI16(data, psvr2CalOffsetGyroBiasX, 10);
  putI16(data, psvr2CalOffsetGyroBiasY, -20);
  putI16(data, psvr2CalOffsetGyroBiasZ, 30);
  putI16(data, psvr2CalOffsetGyroPlusX, 110);
  putI16(data, psvr2CalOffsetGyroMinusX, -90);
  putI16(data, psvr2CalOffsetGyroPlusY, 480);
  putI16(data, psvr2CalOffsetGyroMinusY, -520);
  putI16(data, psvr2CalOffsetGyroPlusZ, 1030);
  putI16(data, psvr2CalOffsetGyroMinusZ, -970);
  putI16(data, psvr2CalOffsetGyroSpeedRef1, 180);
  putI16(data, psvr2CalOffsetGyroSpeedRef2, 180);
  return data;
}

Uint8List makeFeature(int partId, Uint8List chunk) {
  final report = Uint8List(psvr2FeatureReportLength);
  report[0] = psvr2CalibrationFeatureId;
  report[1] = partId;
  report.setRange(2, 2 + psvr2CalibrationChunkLength, chunk);
  psvr2SealFeatureCrc(report);
  return report;
}

void expectClose(List<double> actual, List<double> expected, double eps) {
  expect(actual, hasLength(expected.length));
  for (var i = 0; i < expected.length; i++) {
    expect(actual[i], closeTo(expected[i], eps), reason: 'index $i');
  }
}

void main() {
  group('CRC-32', () {
    test('standard check vector and chaining match Monado crc32_le', () {
      final digits = Uint8List.fromList('123456789'.codeUnits);
      expect(psvr2Crc32(0, digits), 0xcbf43926);
      final first = psvr2Crc32(0, digits, end: 4);
      expect(psvr2Crc32(first, digits, start: 4), 0xcbf43926);
      expect(psvr2Crc32(0, digits, end: 9), 0xcbf43926);
    });

    test('input CRC covers the seed plus the 74 report bytes', () {
      expect(psvr2InputCrcOk(goldenFrame), isTrue);
      expect(
        psvr2Crc32(0, goldenFrame, end: 75),
        ByteData.sublistView(goldenFrame).getUint32(75, Endian.little),
      );
    });

    test('input frame rejects bad length, header, report ID and CRC', () {
      expect(psvr2InputCrcOk(Uint8List(0)), isFalse);
      expect(
        psvr2InputCrcOk(Uint8List.sublistView(goldenFrame, 0, 78)),
        isFalse,
      );
      expect(psvr2InputCrcOk(Uint8List(80)), isFalse);
      final badHeader = Uint8List.fromList(goldenFrame)..[0] = 0xa2;
      expect(psvr2InputCrcOk(badHeader), isFalse);
      final badId = Uint8List.fromList(goldenFrame)..[1] = 0x01;
      expect(psvr2InputCrcOk(badId), isFalse);
      final badPayload = Uint8List.fromList(goldenFrame)..[18] ^= 0x01;
      expect(psvr2InputCrcOk(badPayload), isFalse);
      final badCrc = Uint8List.fromList(goldenFrame)..[75] ^= 0x01;
      expect(psvr2InputCrcOk(badCrc), isFalse);
      psvr2SealInputCrc(badPayload);
      expect(psvr2InputCrcOk(badPayload), isTrue);
    });

    test('feature CRC covers bytes 0..59 and rejects other shapes', () {
      expect(psvr2FeatureCrcOk(goldenPartZero), isTrue);
      expect(psvr2FeatureCrcOk(goldenPartHigh), isTrue);
      expect(psvr2FeatureCrcOk(Uint8List(0)), isFalse);
      expect(
        psvr2FeatureCrcOk(Uint8List.sublistView(goldenPartZero, 0, 63)),
        isFalse,
      );
      expect(psvr2FeatureCrcOk(Uint8List(65)), isFalse);
      final badPayload = Uint8List.fromList(goldenPartZero)..[20] ^= 0x01;
      expect(psvr2FeatureCrcOk(badPayload), isFalse);
      final badCrc = Uint8List.fromList(goldenPartZero)..[60] ^= 0x01;
      expect(psvr2FeatureCrcOk(badCrc), isFalse);
      final badId = Uint8List.fromList(goldenPartZero)..[0] = 0x08;
      expect(psvr2FeatureCrcOk(badId), isFalse);
      psvr2SealFeatureCrc(badPayload);
      expect(psvr2FeatureCrcOk(badPayload), isTrue);
    });
  });

  group('Feature 0x05 calibration', () {
    test('parses Monado calibration math exactly for the golden block', () {
      final data = calibrationBlock();
      final cal = Psvr2Calibration.parse(data)!;
      expect(cal.gyroBias, [10, -20, 30]);
      expect(cal.accelBias, [100.0, -96.0, 0.0]);
      expectClose(cal.gyroScale, [
        math.pi / 100.0,
        math.pi / 500.0,
        math.pi / 1000.0,
      ], 1e-12);
      expectClose(cal.accelScale, [
        9.80665 / 4096.0,
        9.80665 / 4096.0,
        9.80665 / 4096.0,
      ], 1e-12);
    });

    test('non-positive reference rate falls back to 3*pi rad/s', () {
      final data = calibrationBlock();
      putI16(data, psvr2CalOffsetGyroSpeedRef1, 0);
      putI16(data, psvr2CalOffsetGyroSpeedRef2, 0);
      final cal = Psvr2Calibration.parse(data)!;
      expectClose(cal.gyroScale, [
        3 * math.pi / 100.0,
        3 * math.pi / 500.0,
        3 * math.pi / 1000.0,
      ], 1e-12);
    });

    test('zero gyro span or zero accel span rejects the block', () {
      final zeroGyro = calibrationBlock();
      putI16(zeroGyro, psvr2CalOffsetGyroPlusZ, 30);
      putI16(zeroGyro, psvr2CalOffsetGyroMinusZ, 30);
      expect(Psvr2Calibration.parse(zeroGyro), isNull);

      final zeroAccel = calibrationBlock();
      putI16(zeroAccel, psvr2CalOffsetAccelMinusX, 4196);
      expect(Psvr2Calibration.parse(zeroAccel), isNull);

      expect(
        Psvr2Calibration.parse(Uint8List(psvr2CalibrationDataLength - 1)),
        isNull,
      );
      expect(
        Psvr2Calibration.parse(Uint8List(psvr2CalibrationDataLength + 1)),
        isNull,
      );
    });

    test('feature report parser keeps the part ID and 58-byte chunk', () {
      final parsed = Psvr2FeatureReport.parse(goldenPartZero)!;
      expect(parsed.partId, psvr2CalibrationPartId1);
      expect(parsed.data, goldenPartZero.sublist(2, 60));

      final high = Psvr2FeatureReport.parse(goldenPartHigh)!;
      expect(high.partId, psvr2CalibrationPartId2);
      expect(high.data, goldenPartHigh.sublist(2, 60));

      expect(Psvr2FeatureReport.parse(Uint8List(63)), isNull);
      final badCrc = Uint8List.fromList(goldenPartZero)..[60] ^= 1;
      expect(Psvr2FeatureReport.parse(badCrc), isNull);
    });

    test('assembles the golden parts in either order', () {
      final a = Psvr2CalibrationAssembler();
      expect(a.addReport(goldenPartZero), Psvr2CalibrationStatus.stored);
      expect(a.calibration, isNull);
      expect(a.addReport(goldenPartHigh), Psvr2CalibrationStatus.complete);
      final first = a.calibration!;
      expect(first.gyroBias, [10, -20, 30]);
      expect(first.gyroScale[0], closeTo(math.pi / 100.0, 1e-12));

      final b = Psvr2CalibrationAssembler();
      expect(b.addReport(goldenPartHigh), Psvr2CalibrationStatus.stored);
      expect(b.addReport(goldenPartZero), Psvr2CalibrationStatus.complete);
      expect(b.calibration!.gyroBias, first.gyroBias);
      expectClose(b.calibration!.accelScale, first.accelScale, 1e-12);
    });

    test('bad CRC and unknown part IDs are invalid and keep a stored part', () {
      final a = Psvr2CalibrationAssembler();
      expect(a.addReport(goldenPartZero), Psvr2CalibrationStatus.stored);
      final badCrc = Uint8List.fromList(goldenPartHigh)..[60] ^= 1;
      expect(a.addReport(badCrc), Psvr2CalibrationStatus.invalid);
      expect(a.calibration, isNull);
      final unknownPart = makeFeature(
        0x02,
        Uint8List.sublistView(calibrationBlock(), 58),
      );
      expect(a.addReport(unknownPart), Psvr2CalibrationStatus.invalid);
      expect(a.addReport(Uint8List(64)), Psvr2CalibrationStatus.invalid);
      expect(a.addReport(goldenPartHigh), Psvr2CalibrationStatus.complete);
      expect(a.calibration, isNotNull);

      a.reset();
      expect(a.calibration, isNull);
      expect(
        a.addReport(goldenPartHigh),
        Psvr2CalibrationStatus.stored,
        reason: 'reset drops the stored part',
      );
    });

    test('a complete but unusable block completes with no calibration', () {
      final data = calibrationBlock();
      putI16(data, psvr2CalOffsetGyroPlusX, 10);
      putI16(data, psvr2CalOffsetGyroMinusX, 10);
      final a = Psvr2CalibrationAssembler();
      expect(
        a.addReport(makeFeature(0, Uint8List.sublistView(data, 0, 58))),
        Psvr2CalibrationStatus.stored,
      );
      expect(
        a.addReport(
          makeFeature(psvr2CalibrationPartId2, Uint8List.sublistView(data, 58)),
        ),
        Psvr2CalibrationStatus.complete,
      );
      expect(a.calibration, isNull);
    });
  });

  group('PSVR2 decode', () {
    test('default scales apply when no calibration is supplied', () {
      final report = Psvr2InputReport.parse(goldenFrame)!;
      expect(report.stickX, 192);
      expect(report.stickY, 64);
      expect(report.trigger, 200);
      expect(report.buttons0, 0x10);
      expect(report.buttons1, 0x15);
      expect(report.gyroRaw, [210, 480, 1030]);
      expect(report.accelRaw, [4196, -4096, 2048]);
      expect(report.imuTicks, 1000);
      expect(report.temperatureRaw, 42);
      expect(report.battery, 0x65);

      final result = parsePsvr2Frame(
        goldenFrame,
        hand: wmrHandLeft,
        sequence: 55,
        rxTimeUs: 123456,
        tickTracker: Psvr2TickTracker(),
      );
      expect(result.error, isNull);
      final r = result.record!;
      expect(r.flags, 0);
      expect(r.calibrated, isFalse);
      expectClose(r.gyro, [
        210 * math.pi / 1024,
        480 * math.pi / 1024,
        1030 * math.pi / 1024,
      ], 1e-12);
      expectClose(r.accel, [
        4196 * 9.80665 / 4096,
        -4096 * 9.80665 / 4096,
        2048 * 9.80665 / 4096,
      ], 1e-12);
      expect(r.stick, [16384, 16384]);
      expect(r.trackpad, [0, 0]);
      expect(r.trigger, 200);
      expect(r.battery, 0x65);
      expect(r.temperatureRaw, 42);
      expect(r.deviceTicks, 3333);
      expect(r.sequence, 55);
      expect(r.rxTimeUs, 123456);
      expect(r.hand, wmrHandLeft);
      expect(
        r.buttons,
        wmrBtnHome | wmrBtnMenu | wmrBtnSqueeze | wmrBtnThumbstickClick,
      );
    });

    test('valid calibration decodes and sets CALIBRATED', () {
      final cal = Psvr2Calibration.parse(calibrationBlock())!;
      final r = parsePsvr2Frame(
        goldenFrame,
        hand: wmrHandLeft,
        sequence: 1,
        rxTimeUs: 2,
        tickTracker: Psvr2TickTracker(),
        calibration: cal,
      ).record!;
      expect(r.flags & wmrDecodedFlagCalibrated, isNot(0));
      expect(r.calibrated, isTrue);
      expectClose(r.gyro, [2 * math.pi, math.pi, math.pi], 1e-12);
      expectClose(r.accel, [
        9.80665,
        -4000 * 9.80665 / 4096,
        0.5 * 9.80665,
      ], 1e-12);
    });

    test('right-hand buttons map to the right grip and stick click', () {
      final frame = Uint8List.fromList(goldenFrame)
        ..[10] = 0x20
        ..[11] = 0x1a;
      psvr2SealInputCrc(frame);
      final r = parsePsvr2Frame(
        frame,
        hand: wmrHandRight,
        sequence: 1,
        rxTimeUs: 2,
        tickTracker: Psvr2TickTracker(),
      ).record!;
      expect(
        r.buttons,
        wmrBtnHome | wmrBtnMenu | wmrBtnSqueeze | wmrBtnThumbstickClick,
      );
      expect(r.hand, wmrHandRight);
    });

    test('malformed frames and bad CRC are rejected', () {
      final tracker = Psvr2TickTracker();
      expect(
        parsePsvr2Frame(
          goldenFrame,
          hand: 2,
          sequence: 0,
          rxTimeUs: 0,
          tickTracker: tracker,
        ).error,
        Psvr2FrameError.badHand,
      );
      expect(
        parsePsvr2Frame(
          Uint8List.sublistView(goldenFrame, 0, 78),
          hand: wmrHandLeft,
          sequence: 0,
          rxTimeUs: 0,
          tickTracker: tracker,
        ).error,
        Psvr2FrameError.wrongLength,
      );
      for (final mutate in <void Function(Uint8List)>[
        (f) => f[0] = 0xa2,
        (f) => f[1] = 0x01,
      ]) {
        final frame = Uint8List.fromList(goldenFrame);
        mutate(frame);
        expect(
          parsePsvr2Frame(
            frame,
            hand: wmrHandLeft,
            sequence: 0,
            rxTimeUs: 0,
            tickTracker: tracker,
          ).error,
          Psvr2FrameError.badHeader,
        );
      }
      final badCrc = Uint8List.fromList(goldenFrame)..[20] ^= 1;
      expect(
        parsePsvr2Frame(
          badCrc,
          hand: wmrHandLeft,
          sequence: 0,
          rxTimeUs: 0,
          tickTracker: tracker,
        ).error,
        Psvr2FrameError.badCrc,
      );
      expect(Psvr2InputReport.parse(badCrc), isNull);
      expect(
        Psvr2InputReport.parse(Uint8List.sublistView(goldenFrame, 0, 78)),
        isNull,
      );
      // A rejected frame must not consume or advance the tick tracker.
      expect(tracker.deviceTicksFor(300), 1000);
    });

    test('tick conversion uses exact 10/3 device ticks and unwraps', () {
      final tracker = Psvr2TickTracker();
      expect(tracker.deviceTicksFor(300), 1000);
      expect(tracker.deviceTicksFor(1000), 3333);
      expect(tracker.deviceTicksFor(1300), 4333);

      final wrapped = Psvr2TickTracker();
      final before = parsePsvr2Frame(
        frameWithTicks(0xffffff00),
        hand: wmrHandLeft,
        sequence: 10,
        rxTimeUs: 1,
        tickTracker: wrapped,
      ).record!;
      final after = parsePsvr2Frame(
        frameWithTicks(0x00000100),
        hand: wmrHandLeft,
        sequence: 11,
        rxTimeUs: 2,
        tickTracker: wrapped,
      ).record!;
      // 0xFFFFFF00 -> 0x00000100 is 512 IMU ticks; 512 * 10 / 3 = 1706.
      expect((after.deviceTicks - before.deviceTicks) & 0xffffffff, 1706);

      // The same raw words in a fresh tracker show what a stateless parser
      // would do: the second sample jumps back near zero instead of +1706.
      expect(Psvr2TickTracker().deviceTicksFor(0x100), 853);
    });

    test('tick trackers are per controller and reset on reconnect', () {
      final left = Psvr2TickTracker();
      final right = Psvr2TickTracker();
      expect(left.deviceTicksFor(300), 1000);
      expect(right.deviceTicksFor(1000), 3333);
      expect(left.deviceTicksFor(600), 2000);
      expect(right.deviceTicksFor(1300), 4333);

      left.deviceTicksFor(0xffffff00);
      left.reset();
      expect(left.deviceTicksFor(1000), 3333);
      expect(right.deviceTicksFor(1600), 5333);
    });

    test('the reassembler accepts a 79-byte PSVR2 frame', () {
      expect(wmrMaxFrame, 80);
      final r = WmrReassembler();
      final frame = WmrFrame(
        hand: wmrHandLeft,
        sequence: 9,
        data: Uint8List.fromList(goldenFrame),
      );
      final fragments = encodeFrame(frame, 244);
      expect(fragments, hasLength(1));
      expect(r.push(fragments.single), ReassemblyResult.frameComplete);
      expect(r.lastFrame, frame);
      expect(r.lastFrame!.length, 79);
    });
  });
}
