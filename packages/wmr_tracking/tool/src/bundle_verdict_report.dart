import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:wmr_tracking/wmr_tracking.dart';

import 'gate7_replay.dart';
import 'pose_capture_prepare.dart';
import 'pose_filter_tuning.dart';

/// Verdict status for a single row in the Aura sheet report.
enum ReportRowStatus { pass, warning, fail, missing, testerReported }

/// The status of one scored cell.
///
/// The app's speed gate only warns when the speed is out of band. Match it:
/// a metric that passes on in-band samples is a warning, and only a failed
/// metric or a run with no in-band sample fails.
ReportRowStatus scoredCellStatus({
  required bool metricOk,
  required bool speedPassed,
  required int inBandSamples,
}) {
  if (metricOk && speedPassed) return ReportRowStatus.pass;
  if (metricOk && inBandSamples > 0) return ReportRowStatus.warning;
  return ReportRowStatus.fail;
}

/// One row of the `pose-androidxr.md` §10 / §11.6 verdict table.
class ReportRow {
  const ReportRow({
    required this.item,
    required this.section,
    required this.threshold,
    required this.measured,
    required this.status,
    required this.verdict,
  });

  final String item;
  final String section;
  final String threshold;
  final String measured;
  final ReportRowStatus status;
  final String verdict;
}

/// Complete verdict report for one exported TestBundle zip.
class BundleVerdictReport {
  const BundleVerdictReport({
    required this.bundleName,
    required this.sha256,
    required this.rows,
  });

  final String bundleName;
  final String sha256;
  final List<ReportRow> rows;

  bool get anyFailed => rows.any((row) => row.status == ReportRowStatus.fail);

  bool get anyMissing =>
      rows.any((row) => row.status == ReportRowStatus.missing);

  /// Exit code contract:
  /// 0 = all computable rows pass
  /// 1 = any computable row fails
  /// 3 = incomplete (any computable row missing, none failed)
  int get exitCode {
    if (anyFailed) return 1;
    if (anyMissing) return 3;
    return 0;
  }

  /// Renders the single markdown table covering §10 and §11.6.
  String toMarkdown() {
    final buffer = StringBuffer()
      ..writeln('| Item | Section | Threshold | Measured | Verdict |')
      ..writeln('|---|---|---|---|---|');
    for (final row in rows) {
      buffer.writeln(
        '| ${_escape(row.item)} | ${_escape(row.section)} | '
        '${_escape(row.threshold)} | ${_escape(row.measured)} | '
        '${_escape(row.verdict)} |',
      );
    }
    return buffer.toString();
  }

  static String _escape(String value) =>
      value.replaceAll('|', '\\|').replaceAll('\n', ' ');
}

/// A bundle that could not be read or parsed (exit 2).
class BundleReportException implements Exception {
  const BundleReportException(this.message, [this.cause]);

  final String message;
  final Object? cause;

  @override
  String toString() => 'BundleReportException: $message';
}

/// Evaluates an exported TestBundle zip against `pose-androidxr.md` §10 and §11.6.
BundleVerdictReport evaluateTestBundle(File bundleFile) {
  if (!bundleFile.existsSync()) {
    throw BundleReportException('no such bundle: ${bundleFile.path}');
  }
  final Uint8List bytes;
  try {
    bytes = bundleFile.readAsBytesSync();
  } on FileSystemException catch (error) {
    throw BundleReportException('${bundleFile.path}: ${error.message}', error);
  }
  final Archive archive;
  try {
    archive = ZipDecoder().decodeBytes(bytes, verify: true);
    for (final file in archive.files) {
      if (file.isFile) file.readBytes();
    }
  } on ArchiveException catch (error) {
    throw BundleReportException('${bundleFile.path}: ${error.message}', error);
  } on Exception catch (error) {
    throw BundleReportException('${bundleFile.path}: $error', error);
    // ZipDecoder.decodeBytes may throw an Error on corrupt archive offsets.
    // ignore: avoid_catching_errors
  } on Error catch (error) {
    throw BundleReportException('${bundleFile.path}: $error', error);
  }

  final bundleName = bundleFile.uri.pathSegments.lastWhere(
    (segment) => segment.isNotEmpty,
    orElse: () => bundleFile.path,
  );
  final sha256 = _sha256Hex(bytes);

  final diagnostics = _readDiagnostics(archive);
  final hasUnlabelledPoseFiles = _hasUnlabelledPoseRecordings(
    archive,
    diagnostics,
  );

  final List<RecordingInput> rawInputs;
  try {
    rawInputs = readTesterBundleArchive(
      archive,
      sourceName: bundleFile.path,
      allowEmpty: true,
    );
  } on PosePrepareException catch (error) {
    throw BundleReportException(error.message, error);
  }

  // Filter out recordings that have neither recording-level provenance nor
  // diagnostics.json pose_captures labels.
  final validInputs = <RecordingInput>[];
  var sawNoProvenanceInput = hasUnlabelledPoseFiles;
  for (final input in rawInputs) {
    if (input.bundleLabels == null && input.recording.provenance.isEmpty) {
      sawNoProvenanceInput = true;
      continue;
    }
    validInputs.add(input);
  }

  final PreparedCorpus? corpus;
  if (validInputs.isEmpty) {
    corpus = null;
  } else {
    try {
      corpus = prepareCorpus(validInputs, plan: const PoseCorpusPlan());
    } on PosePrepareException catch (error) {
      throw BundleReportException(error.message, error);
    }
  }

  final gate7Row = _evaluateGate7(archive);

  final rows = <ReportRow>[
    ReportRow(
      item: 'Exported TestBundle zip & SHA-256',
      section: '§11.6 (1)',
      threshold: 'valid TestBundle zip',
      measured: '$bundleName (sha256: $sha256)',
      status: ReportRowStatus.pass,
      verdict: 'pass',
    ),
    const ReportRow(
      item: 'Logcat capture (`aura-sitting-<YYYYMMDD>.log`)',
      section: '§11.6 (2)',
      threshold: 'attached logcat',
      measured: '—',
      status: ReportRowStatus.testerReported,
      verdict: 'tester-reported',
    ),
    const ReportRow(
      item: 'Pi bridge 0.3.28 banner, DroidDeck pm path/dumpsys, transport',
      section: '§11.6 (3)',
      threshold: 'recorded (UDS or UDP + token)',
      measured: '—',
      status: ReportRowStatus.testerReported,
      verdict: 'tester-reported',
    ),
    const ReportRow(
      item: 'Gate 1 — capture one frame',
      section: '§10, §11.6 (4)',
      threshold: 'frame captured & LED visibility at 3 distances',
      measured: '—',
      status: ReportRowStatus.testerReported,
      verdict: 'tester-reported',
    ),
    const ReportRow(
      item: 'Gate 2 — permissions & SPATIAL mode',
      section: '§10, §11.6 (4)',
      threshold: 'CAMERA/COARSE/HAND/HEAD; no FINE; SPATIAL supported',
      measured: '—',
      status: ReportRowStatus.testerReported,
      verdict: 'tester-reported',
    ),
    const ReportRow(
      item: 'Gate 2 — joints arriving while gripping',
      section: '§10, §11.6 (4)',
      threshold: 'joints arrive while gripping (else head-relative fallback)',
      measured: '—',
      status: ReportRowStatus.testerReported,
      verdict: 'tester-reported',
    ),
    const ReportRow(
      item: 'Gate 6 — RayNeo / Rokid (optional)',
      section: '§11.6 (4)',
      threshold: 'status/rates recorded or "not run - no hardware"',
      measured: '—',
      status: ReportRowStatus.testerReported,
      verdict: 'tester-reported',
    ),
    gate7Row,
    const ReportRow(
      item: 'Gate 8 — fallback quality (`headRelative`)',
      section: '§10, §11.6 (4)',
      threshold: 'failure of headRelative recorded',
      measured: '—',
      status: ReportRowStatus.testerReported,
      verdict: 'tester-reported',
    ),
    _evaluateCorpusCoverage(
      corpus: corpus,
      sawNoProvenance: sawNoProvenanceInput,
    ),
    ..._evaluateGuidedSpeedChecks(
      corpus: corpus,
      inputs: validInputs,
      sawNoProvenance: sawNoProvenanceInput,
    ),
    const ReportRow(
      item: 'M6-H1 — 5-min stream & sampleTimeNs monotonicity',
      section: '§11.4, §11.6 (4)',
      threshold: 'non-zero, monotonic per hand, <100 ms median',
      measured: '—',
      status: ReportRowStatus.testerReported,
      verdict: 'tester-reported',
    ),
    const ReportRow(
      item: 'M6-H2 — DroidDeck restart recovery',
      section: '§11.4, §11.6 (4)',
      threshold: 'resumes <= 2 s without companion restart',
      measured: '—',
      status: ReportRowStatus.testerReported,
      verdict: 'tester-reported',
    ),
    const ReportRow(
      item: 'M6-H3 — buttons, trigger, stick, orientation',
      section: '§11.4, §11.6 (4)',
      threshold: 'correct hand & inputs in DroidDeck',
      measured: '—',
      status: ReportRowStatus.testerReported,
      verdict: 'tester-reported',
    ),
    const ReportRow(
      item: 'M6-H4 — Wi-Fi toggle continuity & monotonicity',
      section: '§11.4, §11.6 (4)',
      threshold: 'continues across off/on with monotonic sampleTimeNs',
      measured: '—',
      status: ReportRowStatus.testerReported,
      verdict: 'tester-reported',
    ),
    const ReportRow(
      item: 'ONY-1338 control: trigger (analog)',
      section: '§11.5, §11.6 (4)',
      threshold: 'both hands pass in SteamVR',
      measured: '—',
      status: ReportRowStatus.testerReported,
      verdict: 'tester-reported',
    ),
    const ReportRow(
      item: 'ONY-1338 control: grip (squeeze)',
      section: '§11.5, §11.6 (4)',
      threshold: 'both hands pass in SteamVR',
      measured: '—',
      status: ReportRowStatus.testerReported,
      verdict: 'tester-reported',
    ),
    const ReportRow(
      item: 'ONY-1338 control: thumbstick X/Y',
      section: '§11.5, §11.6 (4)',
      threshold: 'both hands pass in SteamVR',
      measured: '—',
      status: ReportRowStatus.testerReported,
      verdict: 'tester-reported',
    ),
    const ReportRow(
      item: 'ONY-1338 control: thumbstick click',
      section: '§11.5, §11.6 (4)',
      threshold: 'both hands pass in SteamVR',
      measured: '—',
      status: ReportRowStatus.testerReported,
      verdict: 'tester-reported',
    ),
    const ReportRow(
      item: 'ONY-1338 control: trackpad X/Y',
      section: '§11.5, §11.6 (4)',
      threshold: 'both hands pass in SteamVR',
      measured: '—',
      status: ReportRowStatus.testerReported,
      verdict: 'tester-reported',
    ),
    const ReportRow(
      item: 'ONY-1338 control: trackpad click',
      section: '§11.5, §11.6 (4)',
      threshold: 'both hands pass in SteamVR',
      measured: '—',
      status: ReportRowStatus.testerReported,
      verdict: 'tester-reported',
    ),
    const ReportRow(
      item: 'ONY-1338 control: trackpad touch',
      section: '§11.5, §11.6 (4)',
      threshold: 'both hands pass in SteamVR',
      measured: '—',
      status: ReportRowStatus.testerReported,
      verdict: 'tester-reported',
    ),
    const ReportRow(
      item: 'ONY-1338 control: menu button',
      section: '§11.5, §11.6 (4)',
      threshold: 'both hands pass in SteamVR',
      measured: '—',
      status: ReportRowStatus.testerReported,
      verdict: 'tester-reported',
    ),
    const ReportRow(
      item: 'HID-role restore check (R1)',
      section: '§11.5, §11.6 (4)',
      threshold: 'HID off during stream; restores after Stop',
      measured: '—',
      status: ReportRowStatus.testerReported,
      verdict: 'tester-reported',
    ),
    const ReportRow(
      item: 'OS key-leak check',
      section: '§11.5, §11.6 (4)',
      threshold: 'no Android OS key events leak to system UI',
      measured: '—',
      status: ReportRowStatus.testerReported,
      verdict: 'tester-reported',
    ),
  ];

  return BundleVerdictReport(
    bundleName: bundleName,
    sha256: sha256,
    rows: rows,
  );
}

Map<String, Object?>? _readDiagnostics(Archive archive) {
  for (final file in archive.files) {
    if (!file.isFile || file.name.split('/').last != 'diagnostics.json') {
      continue;
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(file.content));
    } on FormatException catch (error) {
      throw BundleReportException(
        'diagnostics.json: not valid JSON: ${error.message}',
        error,
      );
    }
    if (decoded is! Map<String, Object?>) {
      throw const BundleReportException(
        'diagnostics.json: must be a JSON object',
      );
    }
    return decoded;
  }
  return null;
}

bool _hasUnlabelledPoseRecordings(
  Archive archive,
  Map<String, Object?>? diagnostics,
) {
  final listed = <String>{};
  final rawList = diagnostics?['pose_captures'];
  if (rawList is List) {
    for (final item in rawList) {
      if (item is Map && item['file'] is String) {
        listed.add((item['file'] as String).split('/').last);
      }
    }
  }
  for (final file in archive.files) {
    if (!file.isFile) continue;
    final name = file.name.split('/').last;
    if (!name.endsWith('.json')) continue;
    if (name == 'diagnostics.json' || name == 'device_environment.json') {
      continue;
    }
    if (listed.contains(name) || name.startsWith('pose_capture_')) continue;
    try {
      final decoded = jsonDecode(utf8.decode(file.content));
      if (decoded is Map && decoded['format'] == PoseRecording.format) {
        return true;
      }
    } catch (_) {
      // Ignore non-JSON or unrelated files.
    }
  }
  return false;
}

ReportRow _evaluateCorpusCoverage({
  required PreparedCorpus? corpus,
  required bool sawNoProvenance,
}) {
  const item = '6-run guided bench corpus coverage';
  const section = '§11.6 (4)';
  const threshold = 'S, D, slow, M, F, occ >= 1 run (>= 14 s for scored)';
  if (corpus == null || corpus.coverage.cells.isEmpty) {
    return ReportRow(
      item: item,
      section: section,
      threshold: threshold,
      measured: '—',
      status: ReportRowStatus.missing,
      verdict: sawNoProvenance
          ? 'missing: no provenance'
          : 'missing: no pose captures in bundle',
    );
  }
  final cells = corpus.coverage.cells;
  final completeCells = cells.where((cell) => cell.complete).length;
  final measured = '$completeCells/${cells.length} cells';
  if (corpus.isComplete) {
    return ReportRow(
      item: item,
      section: section,
      threshold: threshold,
      measured: measured,
      status: ReportRowStatus.pass,
      verdict: 'pass',
    );
  }
  return ReportRow(
    item: item,
    section: section,
    threshold: threshold,
    measured: measured,
    status: ReportRowStatus.missing,
    verdict: 'missing: ${corpus.missingCells.join('; ')}',
  );
}

class _GuidedCellSpec {
  const _GuidedCellSpec({
    required this.hand,
    required this.motion,
    required this.item,
    required this.threshold,
    this.speedCell,
  });

  final TrackedHand hand;
  final PoseMotion motion;
  final String item;
  final String threshold;
  final SpeedGateCell? speedCell;
}

const List<_GuidedCellSpec> _guidedSpecs = [
  _GuidedCellSpec(
    hand: TrackedHand.left,
    motion: PoseMotion.still,
    item: 'Guided speed: LEFT still (0 cm/s)',
    threshold: 'J <= 0.5 mm; speed < 2 cm/s',
    speedCell: SpeedGateCell.still,
  ),
  _GuidedCellSpec(
    hand: TrackedHand.right,
    motion: PoseMotion.heldDrift,
    item: 'Guided speed: RIGHT held, drifting (10-50 cm/s)',
    threshold: 'J_D <= 0.75 mm; speed 10-50 cm/s',
    speedCell: SpeedGateCell.drifting,
  ),
  _GuidedCellSpec(
    hand: TrackedHand.left,
    motion: PoseMotion.slowPan,
    item: 'Guided speed: LEFT slow pan (10 cm/s)',
    threshold: 'L <= 160 ms; speed 7.5-12.5 cm/s',
    speedCell: SpeedGateCell.slowPan,
  ),
  _GuidedCellSpec(
    hand: TrackedHand.right,
    motion: PoseMotion.mediumPan,
    item: 'Guided speed: RIGHT medium pan (50 cm/s)',
    threshold: 'L <= 20 ms; speed 37.5-62.5 cm/s',
    speedCell: SpeedGateCell.mediumPan,
  ),
  _GuidedCellSpec(
    hand: TrackedHand.left,
    motion: PoseMotion.fastFlick,
    item: 'Guided speed: LEFT fast flick (150 cm/s)',
    threshold: 'L <= 20 ms; speed 112.5-187.5 cm/s',
    speedCell: SpeedGateCell.fastFlick,
  ),
  _GuidedCellSpec(
    hand: TrackedHand.right,
    motion: PoseMotion.occlusion,
    item: 'Guided speed: RIGHT occlusion',
    threshold: 'diagnostic',
  ),
];

List<ReportRow> _evaluateGuidedSpeedChecks({
  required PreparedCorpus? corpus,
  required List<RecordingInput> inputs,
  required bool sawNoProvenance,
}) {
  const section = '§8, §10, §11.6 (4)';
  if (corpus == null) {
    final reason = sawNoProvenance
        ? 'missing: no provenance'
        : 'missing: no pose captures in bundle';
    return [
      for (final spec in _guidedSpecs)
        ReportRow(
          item: spec.item,
          section: section,
          threshold: spec.threshold,
          measured: '—',
          status: ReportRowStatus.missing,
          verdict: reason,
        ),
    ];
  }

  final inputByFile = <String, RecordingInput>{
    for (final input in inputs) input.fileName: input,
  };
  const speedEvaluator = SpeedGateEvaluator();
  const filterConfig = PoseFilterConfig();
  final rows = <ReportRow>[];

  for (final spec in _guidedSpecs) {
    final minimum = corpus.plan.minimumRunFor(spec.motion);
    final shortRun = corpus.coverage.shortRuns
        .where(
          (run) =>
              run.labels.hand == spec.hand && run.labels.motion == spec.motion,
        )
        .firstOrNull;
    final matching = corpus.captures
        .where(
          (prepared) =>
              prepared.labels.hand == spec.hand &&
              prepared.labels.motion == spec.motion &&
              prepared.covers(minimum),
        )
        .toList();

    if (matching.isEmpty && spec.motion == PoseMotion.occlusion) {
      // Occlusion is diagnostic (filter-spec §8): not recording it is not
      // incomplete, matching pose_capture_prepare.
      rows.add(
        ReportRow(
          item: spec.item,
          section: section,
          threshold: spec.threshold,
          measured: '—',
          status: ReportRowStatus.pass,
          verdict: 'diagnostic, not recorded',
        ),
      );
      continue;
    }

    if (matching.isEmpty) {
      final missingReason = shortRun != null
          ? 'missing: ${shortRun.description}'
          : 'missing: ${spec.hand.name}/${spec.motion.name}';
      rows.add(
        ReportRow(
          item: spec.item,
          section: section,
          threshold: spec.threshold,
          measured: '—',
          status: ReportRowStatus.missing,
          verdict: missingReason,
        ),
      );
      continue;
    }

    // Prefer androidXr if multiple runtimes are present, otherwise take first.
    final prepared =
        matching
            .where((c) => c.capture.runtime == TrackingVendor.androidXr)
            .firstOrNull ??
        matching.first;
    final sourceFile = prepared.capture.provenance['source_file'] as String?;
    final input = sourceFile == null ? null : inputByFile[sourceFile];
    if (input == null) {
      rows.add(
        ReportRow(
          item: spec.item,
          section: section,
          threshold: spec.threshold,
          measured: '—',
          status: ReportRowStatus.missing,
          verdict: 'missing: source recording for ${spec.item}',
        ),
      );
      continue;
    }
    final metrics = analyzeCapture(prepared.capture, filterConfig);

    if (spec.motion == PoseMotion.occlusion) {
      rows.add(
        ReportRow(
          item: spec.item,
          section: section,
          threshold: spec.threshold,
          measured:
              'L=${metrics.lagMedianMs.toStringAsFixed(1)} ms (diagnostic)',
          status: ReportRowStatus.pass,
          verdict: 'pass',
        ),
      );
      continue;
    }

    final speedResult = speedEvaluator.evaluateRecording(
      input.recording,
      hand: spec.hand,
      cell: spec.speedCell!,
    );
    final speedOk = speedResult.passed;
    final speedMps = speedResult.measuredSpeedMps;
    final speedText = speedMps == null
        ? 'speed=n/a'
        : '${spec.speedCell!.metric == SpeedGateMetric.peak ? 'peak' : 'speed'}='
              '${(speedMps * 100).toStringAsFixed(1)} cm/s';

    late final bool metricOk;
    late final String metricText;
    final failureReasons = <String>[];

    switch (spec.motion) {
      case PoseMotion.still:
        metricOk =
            metrics.jitterSamples > 0 &&
            metrics.jitterMm <= poseFilterJitterLimitMm;
        metricText = 'J=${metrics.jitterMm.toStringAsFixed(3)} mm';
        if (metrics.jitterSamples == 0) {
          failureReasons.add('0 scorable samples');
        } else if (metrics.jitterMm > poseFilterJitterLimitMm) {
          failureReasons.add('J > $poseFilterJitterLimitMm mm');
        }
      case PoseMotion.heldDrift:
        metricOk =
            metrics.driftSamples > 0 &&
            metrics.jitterDriftMm <= poseFilterDriftJitterLimitMm;
        metricText = 'J_D=${metrics.jitterDriftMm.toStringAsFixed(3)} mm';
        if (metrics.driftSamples == 0) {
          failureReasons.add('0 scorable samples');
        } else if (metrics.jitterDriftMm > poseFilterDriftJitterLimitMm) {
          failureReasons.add('J_D > $poseFilterDriftJitterLimitMm mm');
        }
      case PoseMotion.slowPan:
        metricOk = metrics.lagMedianMs <= poseFilterSlowLagLimitMs;
        metricText = 'L=${metrics.lagMedianMs.toStringAsFixed(1)} ms';
        if (!metricOk) {
          failureReasons.add('L > $poseFilterSlowLagLimitMs ms');
        }
      case PoseMotion.mediumPan:
      case PoseMotion.fastFlick:
        metricOk = metrics.lagMedianMs <= poseFilterLagLimitMs;
        metricText = 'L=${metrics.lagMedianMs.toStringAsFixed(1)} ms';
        if (!metricOk) {
          failureReasons.add('L > $poseFilterLagLimitMs ms');
        }
      case PoseMotion.occlusion:
        metricOk = true;
        metricText = 'L=${metrics.lagMedianMs.toStringAsFixed(1)} ms';
    }

    if (!speedOk) {
      failureReasons.add('speed out of ${spec.speedCell!.bandLabel}');
    }
    final status = scoredCellStatus(
      metricOk: metricOk,
      speedPassed: speedOk,
      inBandSamples: speedResult.inBandSamples,
    );
    final passed = status == ReportRowStatus.pass;
    final warning = status == ReportRowStatus.warning;
    final share = PoseSourceShare.fromRecording(
      input.recording,
      hand: spec.hand,
    );
    rows.add(
      ReportRow(
        item: spec.item,
        section: section,
        threshold: spec.threshold,
        measured: '$metricText, $speedText, ${share.label}',
        status: status,
        verdict: passed
            ? 'pass'
            : warning
            ? 'warning (${failureReasons.join(', ')})'
            : 'fail (${failureReasons.join(', ')})',
      ),
    );
  }

  return rows;
}

ReportRow _evaluateGate7(Archive archive) {
  const item = 'Gate 7 — clock test';
  const section = '§10, §11.6 (4)';
  const threshold = 'offset std < 5 ms, < 1% > 100 ms, gap <= 100 ms';

  ArchiveFile? fixtureFile;
  Map<String, Object?>? fixtureDoc;
  for (final file in archive.files) {
    if (!file.isFile || !file.name.endsWith('.json')) continue;
    try {
      final decoded = jsonDecode(utf8.decode(file.content));
      if (decoded is Map<String, Object?> &&
          decoded['format'] == gate7FixtureFormat) {
        fixtureFile = file;
        fixtureDoc = decoded;
        break;
      }
    } catch (_) {
      // Ignore non-JSON or unrelated JSON files.
    }
  }

  if (fixtureFile == null || fixtureDoc == null) {
    return const ReportRow(
      item: item,
      section: section,
      threshold: threshold,
      measured: '—',
      status: ReportRowStatus.missing,
      verdict: 'missing: no Gate 7 capture in bundle',
    );
  }

  final Gate7Fixture fixture;
  try {
    fixture = Gate7Fixture.fromJson(fixtureDoc, defaultName: fixtureFile.name);
  } on Gate7Exception catch (error) {
    throw BundleReportException('${fixtureFile.name}: ${error.message}', error);
  }

  final fixtureDir = fixtureFile.name.contains('/')
      ? fixtureFile.name.substring(0, fixtureFile.name.lastIndexOf('/'))
      : '';
  final relativeTarget = fixtureDir.isEmpty
      ? fixture.captureName
      : '$fixtureDir/${fixture.captureName}';
  final baseTarget = fixture.captureName.split('/').last;

  ArchiveFile? captureFile;
  for (final file in archive.files) {
    if (!file.isFile) continue;
    if (file.name == relativeTarget || file.name == fixture.captureName) {
      captureFile = file;
      break;
    }
  }
  captureFile ??= archive.files
      .where((f) => f.isFile && f.name.split('/').last == baseTarget)
      .firstOrNull;

  if (captureFile == null) {
    return ReportRow(
      item: item,
      section: section,
      threshold: threshold,
      measured: '—',
      status: ReportRowStatus.missing,
      verdict: 'missing: Gate 7 capture ${fixture.captureName}',
    );
  }

  final ControllerCapture capture;
  try {
    capture = ControllerCapture.parse(
      utf8.decode(captureFile.content),
      path: captureFile.name,
      hand: fixture.hand,
    );
  } on Gate7Exception catch (error) {
    throw BundleReportException('${captureFile.name}: ${error.message}', error);
  }

  final result = Gate7Result.replay(fixture, capture);
  final stdMs = (result.stats.offsetStdNs / 1e6).toStringAsFixed(2);
  final stalePct = (result.stats.staleFraction * 100).toStringAsFixed(2);
  final maxGapMs = (result.stats.capture.maxGapNs / 1e6).toStringAsFixed(1);
  return ReportRow(
    item: item,
    section: section,
    threshold: threshold,
    measured: 'offset_std=$stdMs ms, stale=$stalePct%, max_gap=$maxGapMs ms',
    status: result.passed ? ReportRowStatus.pass : ReportRowStatus.fail,
    verdict: result.passed ? 'pass' : 'fail (${result.reasons.join(', ')})',
  );
}

String _sha256Hex(List<int> data) {
  const k = <int>[
    0x428a2f98,
    0x71374491,
    0xb5c0fbcf,
    0xe9b5dba5,
    0x3956c25b,
    0x59f111f1,
    0x923f82a4,
    0xab1c5ed5,
    0xd807aa98,
    0x12835b01,
    0x243185be,
    0x550c7dc3,
    0x72be5d74,
    0x80deb1fe,
    0x9bdc06a7,
    0xc19bf174,
    0xe49b69c1,
    0xefbe4786,
    0x0fc19dc6,
    0x240ca1cc,
    0x2de92c6f,
    0x4a7484aa,
    0x5cb0a9dc,
    0x76f988da,
    0x983e5152,
    0xa831c66d,
    0xb00327c8,
    0xbf597fc7,
    0xc6e00bf3,
    0xd5a79147,
    0x06ca6351,
    0x14292967,
    0x27b70a85,
    0x2e1b2138,
    0x4d2c6dfc,
    0x53380d13,
    0x650a7354,
    0x766a0abb,
    0x81c2c92e,
    0x92722c85,
    0xa2bfe8a1,
    0xa81a664b,
    0xc24b8b70,
    0xc76c51a3,
    0xd192e819,
    0xd6990624,
    0xf40e3585,
    0x106aa070,
    0x19a4c116,
    0x1e376c08,
    0x2748774c,
    0x34b0bcb5,
    0x391c0cb3,
    0x4ed8aa4a,
    0x5b9cca4f,
    0x682e6ff3,
    0x748f82ee,
    0x78a5636f,
    0x84c87814,
    0x8cc70208,
    0x90befffa,
    0xa4506ceb,
    0xbef9a3f7,
    0xc67178f2,
  ];
  final h = <int>[
    0x6a09e667,
    0xbb67ae85,
    0x3c6ef372,
    0xa54ff53a,
    0x510e527f,
    0x9b05688c,
    0x1f83d9ab,
    0x5be0cd19,
  ];

  final bitLen = data.length * 8;
  final padLen = ((data.length + 9 + 63) ~/ 64) * 64;
  final padded = Uint8List(padLen);
  padded.setAll(0, data);
  padded[data.length] = 0x80;
  for (var i = 0; i < 8; i++) {
    padded[padLen - 1 - i] = (bitLen >> (i * 8)) & 0xff;
  }

  int rotr(int x, int n) =>
      ((x & 0xffffffff) >>> n) | ((x << (32 - n)) & 0xffffffff);

  final w = Uint32List(64);
  for (var offset = 0; offset < padded.length; offset += 64) {
    for (var i = 0; i < 16; i++) {
      final j = offset + i * 4;
      w[i] =
          (padded[j] << 24) |
          (padded[j + 1] << 16) |
          (padded[j + 2] << 8) |
          padded[j + 3];
    }
    for (var i = 16; i < 64; i++) {
      final s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >>> 3);
      final s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >>> 10);
      w[i] = (w[i - 16] + s0 + w[i - 7] + s1) & 0xffffffff;
    }

    var a = h[0];
    var b = h[1];
    var c = h[2];
    var d = h[3];
    var e = h[4];
    var f = h[5];
    var g = h[6];
    var hh = h[7];

    for (var i = 0; i < 64; i++) {
      final s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25);
      final ch = (e & f) ^ ((~e) & g);
      final temp1 = (hh + s1 + ch + k[i] + w[i]) & 0xffffffff;
      final s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22);
      final maj = (a & b) ^ (a & c) ^ (b & c);
      final temp2 = (s0 + maj) & 0xffffffff;

      hh = g;
      g = f;
      f = e;
      e = (d + temp1) & 0xffffffff;
      d = c;
      c = b;
      b = a;
      a = (temp1 + temp2) & 0xffffffff;
    }

    h[0] = (h[0] + a) & 0xffffffff;
    h[1] = (h[1] + b) & 0xffffffff;
    h[2] = (h[2] + c) & 0xffffffff;
    h[3] = (h[3] + d) & 0xffffffff;
    h[4] = (h[4] + e) & 0xffffffff;
    h[5] = (h[5] + f) & 0xffffffff;
    h[6] = (h[6] + g) & 0xffffffff;
    h[7] = (h[7] + hh) & 0xffffffff;
  }

  return [for (final word in h) word.toRadixString(16).padLeft(8, '0')].join();
}
