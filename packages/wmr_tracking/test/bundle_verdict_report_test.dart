import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:archive/archive.dart';
import 'package:test/test.dart';
import 'package:vector_math/vector_math_64.dart';
import 'package:wmr_tracking/wmr_tracking.dart';

import '../tool/src/bundle_verdict_report.dart';
import '../tool/src/pose_filter_tuning.dart';

PoseRecording _syntheticRecording({
  required TrackedHand hand,
  required String segment,
  required Duration span,
  required Vector3 Function(double tSeconds) positionAt,
  bool withProvenance = true,
  double rateHz = 60.0,
}) {
  final count = (span.inMilliseconds / 1000.0 * rateHz).round() + 1;
  final stepNs = span.inMicroseconds * 1000 ~/ (count - 1);
  final samples = <PoseRecordingSample>[];
  for (var i = 0; i < count; i++) {
    final timeNs = 1000000000 + i * stepNs;
    final t = i * stepNs / 1e9;
    final pose = TrackedPose(
      pose: Pose(translation: positionAt(t), rotation: Quaternion.identity()),
    );
    final frame = TrackingFrame(
      timeNs: timeNs,
      hostTimeNs: timeNs,
      leftHand: hand == TrackedHand.left
          ? HandPose(hand: hand, palm: pose)
          : null,
      rightHand: hand == TrackedHand.right
          ? HandPose(hand: hand, palm: pose)
          : null,
    );
    samples.add(PoseRecordingSample(hostTimeNs: timeNs, tracking: frame));
  }
  return PoseRecording(
    samples: samples,
    provenance: withProvenance
        ? {
            'kind': 'synthetic',
            'runtime': 'androidXr',
            'hand': hand.name.toUpperCase(),
            'motion': segment,
            'run_index': 1,
            'app_commit': 'abc1234',
            'firmware_sha': 'def5678',
            'anchor_rate_hz': rateHz,
            'seconds': span.inSeconds,
          }
        : const {},
  );
}

Vector3 _stillPos(double t) => Vector3(0.2, -0.25, -0.35);

Vector3 _driftPos(double t) => Vector3(0.2 + 0.25 * t, -0.25, -0.35);

Vector3 _slowPanPos(double t) => Vector3(0.2 + 0.10 * t, -0.25, -0.35);

Vector3 _mediumPanPos(double t) => Vector3(0.2 + 0.50 * t, -0.25, -0.35);

Vector3 _fastFlickPos(double t) {
  // Periodic 0.3 s flicks at 1.50 m/s every 2.0 s.
  final cycle = t % 2.0;
  final x = cycle < 0.3
      ? 0.2 + 1.50 * cycle
      : cycle < 0.6
      ? 0.2 + 1.50 * (0.6 - cycle)
      : 0.2;
  return Vector3(x, -0.25, -0.35);
}

Vector3 _fastStillPos(double t) =>
    // 0.15 m/s motion in a still cell -> over the 2 cm/s speed gate and >0.5 mm.
    Vector3(0.2 + 0.15 * t + 0.002 * math.sin(20 * t), -0.25, -0.35);

File _writeBundle(
  Directory dir,
  String name, {
  required Map<String, List<int>> entries,
}) {
  final archive = Archive();
  for (final entry in entries.entries) {
    archive.addFile(ArchiveFile(entry.key, entry.value.length, entry.value));
  }
  final file = File('${dir.path}/$name')
    ..writeAsBytesSync(ZipEncoder().encodeBytes(archive));
  return file;
}

Map<String, List<int>> _fullBundleEntries({
  bool includeGate7 = true,
  bool includeOcclusion = true,
  bool withProvenance = true,
  Duration stillSpan = const Duration(seconds: 15),
  Vector3 Function(double t) stillPos = _stillPos,
}) {
  final recordings = <String, PoseRecording>{
    'pose_capture_androidXr_left_still.json': _syntheticRecording(
      hand: TrackedHand.left,
      segment: 'still',
      span: stillSpan,
      positionAt: stillPos,
      withProvenance: withProvenance,
    ),
    'pose_capture_androidXr_right_drifting.json': _syntheticRecording(
      hand: TrackedHand.right,
      segment: 'drifting',
      span: const Duration(seconds: 15),
      positionAt: _driftPos,
      withProvenance: withProvenance,
    ),
    'pose_capture_androidXr_left_slow_pan.json': _syntheticRecording(
      hand: TrackedHand.left,
      segment: 'slow_pan',
      span: const Duration(seconds: 18),
      positionAt: _slowPanPos,
      withProvenance: withProvenance,
    ),
    'pose_capture_androidXr_right_medium_pan.json': _syntheticRecording(
      hand: TrackedHand.right,
      segment: 'medium_pan',
      span: const Duration(seconds: 15),
      positionAt: _mediumPanPos,
      withProvenance: withProvenance,
    ),
    'pose_capture_androidXr_left_fast_flick.json': _syntheticRecording(
      hand: TrackedHand.left,
      segment: 'fast_flick',
      span: const Duration(seconds: 20),
      positionAt: _fastFlickPos,
      withProvenance: withProvenance,
    ),
    if (includeOcclusion)
      'pose_capture_androidXr_right_occlusion.json': _syntheticRecording(
        hand: TrackedHand.right,
        segment: 'occlusion',
        span: const Duration(seconds: 15),
        positionAt: _slowPanPos,
        withProvenance: withProvenance,
      ),
  };

  final entries = <String, List<int>>{
    if (withProvenance)
      'diagnostics.json': utf8.encode(
        jsonEncode({
          'format': 'wmr-test-bundle/1',
          'app': {'name': 'wmr_companion_app', 'commit': 'abc1234'},
          'pose_captures': [
            {
              'file': 'pose_capture_androidXr_left_still.json',
              'runtime': 'androidXr',
              'hand': 'left',
              'segment': 'still',
              'run': 1,
            },
            {
              'file': 'pose_capture_androidXr_right_drifting.json',
              'runtime': 'androidXr',
              'hand': 'right',
              'segment': 'drifting',
              'run': 1,
            },
            {
              'file': 'pose_capture_androidXr_left_slow_pan.json',
              'runtime': 'androidXr',
              'hand': 'left',
              'segment': 'slow_pan',
              'run': 1,
            },
            {
              'file': 'pose_capture_androidXr_right_medium_pan.json',
              'runtime': 'androidXr',
              'hand': 'right',
              'segment': 'medium_pan',
              'run': 1,
            },
            {
              'file': 'pose_capture_androidXr_left_fast_flick.json',
              'runtime': 'androidXr',
              'hand': 'left',
              'segment': 'fast_flick',
              'run': 1,
            },
            if (includeOcclusion)
              {
                'file': 'pose_capture_androidXr_right_occlusion.json',
                'runtime': 'androidXr',
                'hand': 'right',
                'segment': 'occlusion',
                'run': 1,
              },
          ],
        }),
      ),
    for (final entry in recordings.entries)
      entry.key: utf8.encode(entry.value.encode()),
  };

  if (includeGate7) {
    entries['gate7/stable_offset.json'] = File(
      'tool/fixtures/gate7/stable_offset.json',
    ).readAsBytesSync();
    entries['gate7/stable_offset.txt'] = File(
      'tool/fixtures/gate7/stable_offset.txt',
    ).readAsBytesSync();
  }

  return entries;
}

void main() {
  late Directory temp;

  test('PoseSourceShare reports a 22% headRelative run', () {
    ControllerPose pose(ControllerPoseSource source) => ControllerPose(
      hand: TrackedHand.right,
      hostTimeNs: 0,
      orientation: Quaternion.identity(),
      source: source,
    );
    final share = PoseSourceShare.of([
      for (var i = 0; i < 100; i++)
        pose(
          i < 22
              ? ControllerPoseSource.headRelative
              : ControllerPoseSource.handAnchor,
        ),
    ]);

    expect(share.headRelativeFraction, closeTo(0.22, 1e-9));
    expect(share.label, contains('headRelative 22.0%'));
  });

  group('scoredCellStatus for the fast-flick cell', () {
    const cell = SpeedGateCell.fastFlick;
    SpeedGateResult gate({required int inBand}) => SpeedGateResult(
      cell: cell,
      status: SpeedGateStatus.warning,
      sampleCount: 100,
      gatedSamples: 100,
      inBandSamples: inBand,
      medianSpeedMps: 1.0,
      peakSpeedMps: 2.227,
      reason: 'peak out of band',
    );

    ReportRowStatus status(double lagMs, {int inBand = 12}) => scoredCellStatus(
      metricOk: lagMs <= poseFilterLagLimitMs,
      speedPassed: gate(inBand: inBand).passed,
      inBandSamples: gate(inBand: inBand).inBandSamples,
    );

    test('peak 2.227 m/s with L 7 ms is a warning', () {
      expect(status(7), ReportRowStatus.warning);
    });

    test('peak 2.227 m/s with L 25 ms fails', () {
      expect(status(25), ReportRowStatus.fail);
    });

    test('no sample in band fails even when lag passes', () {
      expect(status(7, inBand: 0), ReportRowStatus.fail);
    });
  });

  setUp(() {
    temp = Directory.systemTemp.createTempSync('wmr_bundle_verdict_test_');
  });

  tearDown(() {
    if (temp.existsSync()) temp.deleteSync(recursive: true);
  });

  test('full passing bundle exits 0 and prints §10/§11.6 table', () {
    final bundle = _writeBundle(
      temp,
      'full_passing.zip',
      entries: _fullBundleEntries(),
    );
    final report = evaluateTestBundle(bundle);

    expect(report.exitCode, 0);
    expect(report.anyFailed, isFalse);
    expect(report.anyMissing, isFalse);

    final digest = Process.runSync('sha256sum', [bundle.path]).stdout as String;
    expect(report.sha256, digest.split(' ').first);

    final md = report.toMarkdown();
    expect(md, contains('| Item | Section | Threshold | Measured | Verdict |'));
    expect(md, contains('Gate 7 — clock test'));
    expect(md, contains('6-run guided bench corpus coverage'));
    expect(md, contains('Guided speed: LEFT still (0 cm/s)'));
    expect(md, contains('Guided speed: RIGHT held, drifting (10-50 cm/s)'));
    expect(md, contains('Guided speed: LEFT slow pan (10 cm/s)'));
    expect(md, contains('Guided speed: RIGHT medium pan (50 cm/s)'));
    expect(md, contains('Guided speed: LEFT fast flick (150 cm/s)'));
    expect(md, contains('Guided speed: RIGHT occlusion'));
    expect(md, contains('tester-reported'));
    expect(md, contains('ONY-1338 control: trigger (analog)'));
    expect(md, contains('HID-role restore check (R1)'));
    expect(md, contains('OS key-leak check'));
  });

  test('no occlusion run is diagnostic, not missing, and exits 0', () {
    final bundle = _writeBundle(
      temp,
      'no_occlusion.zip',
      entries: _fullBundleEntries(includeOcclusion: false),
    );
    final report = evaluateTestBundle(bundle);

    expect(report.exitCode, 0);
    final row = report.rows.firstWhere((r) => r.item.contains('occlusion'));
    expect(row.status, ReportRowStatus.pass);
    expect(row.verdict, 'diagnostic, not recorded');
  });

  test('one speed cell over its threshold exits 1', () {
    final bundle = _writeBundle(
      temp,
      'speed_fail.zip',
      entries: _fullBundleEntries(stillPos: _fastStillPos),
    );
    final report = evaluateTestBundle(bundle);

    expect(report.exitCode, 1);
    final stillRow = report.rows.firstWhere(
      (r) => r.item.contains('LEFT still'),
    );
    expect(stillRow.status, ReportRowStatus.fail);
    expect(stillRow.verdict, startsWith('fail'));
  });

  test('a short run (<14 s) is counted as missing and exits 3', () {
    final bundle = _writeBundle(
      temp,
      'short_run.zip',
      entries: _fullBundleEntries(stillSpan: const Duration(seconds: 10)),
    );
    final report = evaluateTestBundle(bundle);

    expect(report.exitCode, 3);
    final corpusRow = report.rows.firstWhere(
      (r) => r.item.contains('corpus coverage'),
    );
    expect(corpusRow.status, ReportRowStatus.missing);
    expect(corpusRow.verdict, startsWith('missing:'));

    final stillRow = report.rows.firstWhere(
      (r) => r.item.contains('LEFT still'),
    );
    expect(stillRow.status, ReportRowStatus.missing);
    expect(stillRow.verdict, startsWith('missing:'));
  });

  test('no provenance is counted as missing and exits 3', () {
    final bundle = _writeBundle(
      temp,
      'no_provenance.zip',
      entries: _fullBundleEntries(withProvenance: false),
    );
    final report = evaluateTestBundle(bundle);

    expect(report.exitCode, 3);
    final corpusRow = report.rows.firstWhere(
      (r) => r.item.contains('corpus coverage'),
    );
    expect(corpusRow.status, ReportRowStatus.missing);
    expect(corpusRow.verdict, 'missing: no provenance');
  });

  test('corrupt zip throws BundleReportException and CLI exits 2', () {
    const name = 'pose_capture_androidXr_left_still.json';
    final archive = Archive();
    final payload = utf8.encode('{"note":"${'x' * 4000}"}');
    archive.addFile(ArchiveFile(name, payload.length, payload));
    final encoded = ZipEncoder().encodeBytes(archive);
    final corrupt = List<int>.from(encoded);
    corrupt[30 + utf8.encode(name).length] ^= 0xff;
    final bundle = File('${temp.path}/corrupt.zip')..writeAsBytesSync(corrupt);

    expect(
      () => evaluateTestBundle(bundle),
      throwsA(isA<BundleReportException>()),
    );

    final result = Process.runSync(Platform.resolvedExecutable, [
      'run',
      'tool/bundle_verdict_report.dart',
      '--bundle',
      bundle.path,
    ]);
    expect(result.exitCode, 2);
  });

  test('bundle without a Gate 7 capture marks Gate 7 missing, not fail', () {
    final bundle = _writeBundle(
      temp,
      'no_gate7.zip',
      entries: _fullBundleEntries(includeGate7: false),
    );
    final report = evaluateTestBundle(bundle);

    expect(report.exitCode, 3);
    expect(report.anyFailed, isFalse);
    final gate7Row = report.rows.firstWhere((r) => r.item.contains('Gate 7'));
    expect(gate7Row.status, ReportRowStatus.missing);
    expect(gate7Row.verdict, 'missing: no Gate 7 capture in bundle');
  });
}
