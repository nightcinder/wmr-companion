import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:wmr_core/domain/stick_centre.dart';
import 'package:wmr_tracking/wmr_tracking.dart';
import 'package:wmr_tracking_dispatch/wmr_tracking_dispatch.dart';

/// Unity relay frame timing and hand presence over one observation window.
///
/// Computed in Dart from the frames the app received, so a stalled or
/// half-working relay shows up as a low rate, a long gap or a low per-hand
/// presence ratio instead of an absent stream.
class HandTrackingDiagnostics {
  const HandTrackingDiagnostics({
    this.frameCount = 0,
    this.effectiveHz,
    this.maxGapMs,
    this.leftHandPresenceRatio,
    this.rightHandPresenceRatio,
    this.poseSourceCounts = const {},
  });

  /// Relay frames received in the window.
  final int frameCount;

  /// `(frames - 1) / span` between the first and last frame, null below two.
  final double? effectiveHz;

  /// Longest gap between two consecutive frames in ms, null below two frames.
  final double? maxGapMs;

  /// Fraction of frames that carried a tracked left/right hand, null when no
  /// frame arrived.
  final double? leftHandPresenceRatio;
  final double? rightHandPresenceRatio;

  /// Viewer updates per [ControllerPoseSource], only for sources observed.
  final Map<ControllerPoseSource, int> poseSourceCounts;

  Map<String, Object?> toJson() => {
    'relay_frame_count': frameCount,
    'effective_hz': effectiveHz,
    'max_gap_ms': maxGapMs,
    'left_hand_presence_ratio': leftHandPresenceRatio,
    'right_hand_presence_ratio': rightHandPresenceRatio,
    'pose_source_counts': {
      for (final source in ControllerPoseSource.values)
        if (poseSourceCounts[source] != null)
          source.name: poseSourceCounts[source],
    },
  };
}

/// Accumulates [HandTrackingDiagnostics] from relay frames and fused poses.
class HandTrackingAccumulator {
  int _frameCount = 0;
  int? _firstNs;
  int? _lastNs;
  int _maxGapNs = 0;
  int _leftFrames = 0;
  int _rightFrames = 0;
  final Map<ControllerPoseSource, int> _poseSources = {};

  void addFrame(TrackingFrame frame) {
    final time = frame.fusionTimeNs;
    _frameCount++;
    if (frame.leftHand != null) _leftFrames++;
    if (frame.rightHand != null) _rightFrames++;
    final last = _lastNs;
    if (last == null) {
      _firstNs = time;
    } else if (time > last && time - last > _maxGapNs) {
      _maxGapNs = time - last;
    }
    _lastNs = time;
  }

  void addPose(ControllerPoseSource source) {
    _poseSources[source] = (_poseSources[source] ?? 0) + 1;
  }

  void clear() {
    _frameCount = 0;
    _firstNs = null;
    _lastNs = null;
    _maxGapNs = 0;
    _leftFrames = 0;
    _rightFrames = 0;
    _poseSources.clear();
  }

  HandTrackingDiagnostics get diagnostics {
    final first = _firstNs;
    final last = _lastNs;
    final spanNs = first == null || last == null ? 0 : last - first;
    return HandTrackingDiagnostics(
      frameCount: _frameCount,
      effectiveHz: _frameCount < 2 || spanNs <= 0
          ? null
          : (_frameCount - 1) * 1e9 / spanNs,
      maxGapMs: _frameCount < 2 ? null : _maxGapNs / 1e6,
      leftHandPresenceRatio: _frameCount == 0
          ? null
          : _leftFrames / _frameCount,
      rightHandPresenceRatio: _frameCount == 0
          ? null
          : _rightFrames / _frameCount,
      poseSourceCounts: Map.unmodifiable(_poseSources),
    );
  }
}

/// One connected bridge, as the diagnostics and the manifest describe it.
class BundleBridge {
  const BundleBridge({
    required this.id,
    this.transport,
    this.firmwareVersion,
    this.firmwareMalformed = false,
    this.firmwareFeaturePresent = false,
    this.firmwareUnavailable = false,
    this.features = const [],
    this.mtu,
    this.rssi,
    this.connectionIntervalUs,
    this.phy,
    this.linkState,
    this.mode,
    this.rateHz = const [],
    this.loss = const [],
    this.stalled = false,
    this.silentForMs,
  });

  final String id;

  /// `BLE` or `Wi-Fi`, when the screen knows it.
  final String? transport;

  /// The FF16 string, null when the bridge did not report one.
  final String? firmwareVersion;
  final bool firmwareMalformed;

  /// Whether the GATT table offered FF16 at all.
  final bool firmwareFeaturePresent;

  /// True when service discovery failed, so no FF16 read can happen.
  final bool firmwareUnavailable;

  /// Offered FF characteristics, by enum name.
  final List<String> features;

  final int? mtu;
  final int? rssi;
  final int? connectionIntervalUs;
  final String? phy;
  final String? linkState;
  final String? mode;
  final List<double> rateHz;
  final List<double?> loss;

  /// True when [BridgeLinkSnapshot.stalled] reported the connected link silent.
  final bool stalled;

  /// Milliseconds since the last accepted record when known, from
  /// [BridgeLinkSnapshot.silentFor].
  final int? silentForMs;

  Map<String, Object?> toJson() => {
    'id': id,
    if (transport != null) 'transport': transport,
    'firmware': {
      'source': 'FF16',
      'version': firmwareVersion,
      'malformed': firmwareMalformed,
      'feature_present': firmwareFeaturePresent,
      'unavailable': firmwareUnavailable,
      'features': features,
    },
    'mtu': mtu,
    'link': {
      'state': linkState,
      'rssi_dbm': rssi,
      'connection_interval_us': connectionIntervalUs,
      'phy': phy,
    },
    'stream': {
      'mode': mode,
      'rate_hz': [for (final rate in rateHz) _finite(rate)],
      'loss': [for (final value in loss) _finite(value)],
      'stalled': stalled,
      'silent_for_ms': silentForMs,
    },
  };
}

double? _finite(double? value) =>
    value != null && value.isFinite ? value : null;

/// One guided bench step, as the manifest records it.
class BenchBundleStep {
  const BenchBundleStep({
    required this.id,
    required this.status,
    this.summary,
    this.detail,
    this.data = const {},
  });

  final String id;

  /// `done`, `skipped`, `failed`, `running` or `not_run`.
  final String status;

  /// What the step produced, when it produced something.
  final String? summary;

  /// Why it failed, when it did.
  final String? detail;
  final Map<String, Object?> data;

  Map<String, Object?> toJson() => {
    'id': id,
    'status': status,
    if (summary != null) 'summary': summary,
    if (detail != null) 'detail': detail,
    if (data.isNotEmpty) 'data': data,
  };
}

/// The guided bench run that produced this bundle, in step order.
class BenchBundleRun {
  const BenchBundleRun(this.steps, {this.mode = '3dof_only'});

  final List<BenchBundleStep> steps;

  /// `3dof_only`, `6dof_only` or `combined`.
  final String mode;

  int get done => steps.where((s) => s.status == 'done').length;
  int get skipped => steps.where((s) => s.status == 'skipped').length;
  int get failed => steps.where((s) => s.status == 'failed').length;

  BenchBundleStep? step(String id) {
    for (final step in steps) {
      if (step.id == id) return step;
    }
    return null;
  }

  Map<String, Object?> toJson() => {
    'mode': mode,
    'steps': [for (final step in steps) step.toJson()],
  };
}

/// Zip name for one corpus file. Run 1 keeps the short name; later runs get a
/// `_runN` suffix so four runs of the same hand/class cannot overwrite.
String poseCaptureFileName({
  required String runtime,
  required String hand,
  required String segment,
  int run = 1,
}) =>
    'pose_capture_${runtime}_${hand.toLowerCase()}_$segment'
    '${run > 1 ? '_run$run' : ''}.json';

/// One recorded 6DoF pose file and the labels its zip name uses.
class PoseCaptureFile {
  const PoseCaptureFile({
    required this.path,
    required this.runtime,
    required this.hand,
    required this.segment,
    this.run = 1,
    this.anchorRateHz,
    this.handAnchorFraction,
    this.headRelativeFraction,
  });

  final String path;

  /// `androidXr`, `viture` or `xreal`.
  final String runtime;

  /// `left` or `right`.
  final String hand;

  /// [PoseSegment.id] from the guided bench.
  final String segment;

  /// Run index within this hand/class, starting at 1.
  final int run;

  /// Measured anchor rate recorded in the pose file's provenance block.
  final double? anchorRateHz;

  /// Share of fused samples positioned by the hand anchor (0..1).
  final double? handAnchorFraction;

  /// Share of fused samples positioned by the `headRelative` fallback (0..1).
  final double? headRelativeFraction;

  String get fileName => path.split(RegExp(r'[\\/]')).last;

  Map<String, Object?> toJson() => {
    'file': fileName,
    'runtime': runtime,
    'hand': hand,
    'segment': segment,
    'run': run,
    if (anchorRateHz != null) 'anchor_rate_hz': anchorRateHz,
    if (handAnchorFraction != null) 'hand_anchor_fraction': handAnchorFraction,
    if (headRelativeFraction != null)
      'head_relative_fraction': headRelativeFraction,
  };
}

/// Everything one zip needs, gathered from the app's current state and disk.
class TestBundleInput {
  const TestBundleInput({
    required this.now,
    required this.appVersion,
    required this.phone,
    required this.androidVersion,
    required this.streamMode,
    this.appCommit = 'unknown',
    this.streamFault,
    this.rawStats,
    this.decodedStats,
    this.bridges = const [],
    this.latencyFiles = const [],
    this.captureFiles = const [],
    this.imuFiles = const [],
    this.poseCaptures = const [],
    this.benchRun,
    this.benchRuntime,
    this.deviceEnvironment,
    this.firmwareSha,
    this.wifiFallback = false,
    this.activeLeg,
    this.bleFallbackState = 'disabled',
    this.bleFallbackCandidateCount,
    this.bleFallbackReason,
    this.linkTimeline,
    this.stickSettings = const StickSettings(),
    this.handTrackingDiagnostics = const HandTrackingDiagnostics(),
  });

  /// Local time; the file name uses its date and the manifest its timestamp.
  final DateTime now;

  /// `0.2.2+4` from the package metadata.
  final String appVersion;

  /// Short git commit the APK was built from, or `unknown`.
  final String appCommit;

  /// Manufacturer and model, or the platform's own description.
  final String phone;

  /// `Android 14 (API 34)`.
  final String androidVersion;

  final String streamMode;
  final String? streamFault;

  /// Per-hand raw counters, when the service has them.
  final Map<String, Object?>? rawStats;

  /// Per-hand decoded counters, when the service has them.
  final Map<String, Object?>? decodedStats;

  final List<BundleBridge> bridges;

  /// Files of the latest saved latency run (JSON, CSV, echo CSV).
  final List<String> latencyFiles;

  /// Every saved FF11 capture.
  final List<String> captureFiles;

  /// Every saved raw `.wmrimu` recording.
  final List<String> imuFiles;

  /// 6DoF pose recordings from the guided bench.
  final List<PoseCaptureFile> poseCaptures;

  /// The guided bench run, null when the tester exported without one.
  final BenchBundleRun? benchRun;

  /// The attached hand-tracking runtime, when the capture step ran.
  final String? benchRuntime;

  /// The USB, display and XR facts probed at export time.
  final DeviceEnvironmentSnapshot? deviceEnvironment;

  /// The attached bridge's firmware identity, null without a bridge.
  final String? firmwareSha;

  /// Whether the Wi-Fi link was the opt-in TCP-first link with a BLE GATT
  /// fallback.
  final bool wifiFallback;

  /// `TCP` or `BLE` while a [wifiFallback] link is up, null otherwise.
  final String? activeLeg;

  /// Readiness state of the BLE fallback (`disabled`, `scanning`,
  /// `candidate_unverified`, `ready`, `active`, `permission_denied`,
  /// `bluetooth_off`, `bluetooth_unavailable`, `no_candidate`).
  final String bleFallbackState;

  /// Number of BLE fallback candidates currently known, or null when disabled.
  final int? bleFallbackCandidateCount;

  /// Sanitized reason for the current [bleFallbackState], if any.
  final String? bleFallbackReason;

  /// The composite link's switch marks, as
  /// `CompositeBleTransport.linkTimelineFor` recorded them: the
  /// `<mark>_us` keys of the most recent leg switch in microseconds on
  /// the link's monotonic clock, its dial-attempt count, that episode's
  /// frozen pre-stall anchor as `episode_last_tcp_record_us`, plus an
  /// `episodes` list of the finished episodes before it, each carrying
  /// the same keys with its own frozen `last_tcp_record_us`. Null for a
  /// plain Wi-Fi or BLE link, or before the first switch.
  final Map<String, Object?>? linkTimeline;

  /// Dead zone, rest-centre learning and the per-hand centres on screen.
  final StickSettings stickSettings;

  /// Relay timing, per-hand presence and fused pose sources from the attached
  /// tracking source's observation window.
  final HandTrackingDiagnostics handTrackingDiagnostics;
}

/// What one export produced, for the screen and for tests.
class TestBundle {
  const TestBundle({
    required this.path,
    required this.fileName,
    required this.present,
    required this.missing,
  });

  final String path;
  final String fileName;

  /// Human-readable entries that made it into the zip.
  final List<String> present;

  /// Human-readable entries that did not, with the reason.
  final List<String> missing;
}

/// Writes `wmr-ext-<yyyyMMdd>.zip` into [directory].
///
/// The manifest and the README are always written. Diagnostics, the latest
/// latency run and the captures are added when they exist; [TestBundle.missing]
/// and the README name every artifact that did not.
Future<TestBundle> writeTestBundle(
  TestBundleInput input,
  Directory directory,
) async {
  await directory.create(recursive: true);
  final fileName = 'wmr-ext-${_date(input.now)}.zip';
  final path = '${directory.path}${Platform.pathSeparator}$fileName';

  final present = <String>[
    '`manifest.md` — date, phone, Android version, firmware, MTU',
    '`diagnostics.json` — app, FF16 firmware, MTU, stream and link stats, '
        'composite leg, link-switch timeline, stick settings and relay '
        'hand-tracking stats',
  ];
  final missing = <String>[];
  final files = <String, List<int>>{};

  for (final source in input.latencyFiles) {
    final name = 'latency/${_baseName(source)}';
    final bytes = await _read(source);
    if (bytes == null) {
      missing.add('Latest latency file `$name` — the saved file was missing.');
      continue;
    }
    files[name] = bytes;
  }
  final latencyNames = [
    for (final source in input.latencyFiles)
      if (files.containsKey('latency/${_baseName(source)}'))
        'latency/${_baseName(source)}',
  ];
  if (latencyNames.isEmpty) {
    missing.add(
      'Latest latency run — none saved. Run the latency test, then export '
      'again.',
    );
  } else {
    present.add('Latest latency run: ${latencyNames.join(', ')}');
  }

  final captureNames = <String>[];
  for (final source in input.captureFiles) {
    final name = 'captures/${_baseName(source)}';
    final bytes = await _read(source);
    if (bytes == null) {
      missing.add('FF11 capture `$name` — the saved file was missing.');
      continue;
    }
    files[name] = bytes;
    captureNames.add(name);
  }
  if (captureNames.isEmpty) {
    missing.add(
      'FF11 captures — none saved. Record one on the Capture screen, then '
      'export again.',
    );
  } else {
    present.add(
      'FF11 captures: ${captureNames.length} file(s) '
      '(${captureNames.join(', ')})',
    );
  }

  final imuNames = <String>[];
  for (final source in input.imuFiles) {
    final name = 'imu/${_baseName(source)}';
    final bytes = await _read(source);
    if (bytes == null) {
      missing.add('Raw IMU log `$name` — the saved file was missing.');
      continue;
    }
    files[name] = bytes;
    imuNames.add(name);
  }
  if (imuNames.isNotEmpty) {
    present.add(
      'Raw IMU logs: ${imuNames.length} file(s) (${imuNames.join(', ')})',
    );
  }

  final poseNames = <String>[];
  for (final pose in input.poseCaptures) {
    final name = poseCaptureName(pose);
    final bytes = await _read(pose.path);
    if (bytes == null) {
      missing.add('6DoF pose capture `$name` — the saved file was missing.');
      continue;
    }
    files[name] = bytes;
    poseNames.add(name);
  }
  if (poseNames.isNotEmpty) {
    present.add(
      '6DoF pose captures: ${poseNames.length} file(s) '
      '(${poseNames.join(', ')})',
    );
  }

  final carinaNames = <String>[];
  for (final directoryPath in _carinaDirectories(input.benchRun)) {
    final directory = Directory(directoryPath);
    if (!await directory.exists()) {
      missing.add(
        'Carina output directory `${_baseName(directoryPath)}` — the saved '
        'directory was missing.',
      );
      continue;
    }
    final prefix = 'carina/${_baseName(directoryPath)}';
    await for (final entity in directory.list(
      recursive: true,
      followLinks: false,
    )) {
      if (entity is! File) continue;
      final relative = entity.path
          .substring(directory.path.length + 1)
          .replaceAll('\\', '/');
      final name = '$prefix/$relative';
      final bytes = await _read(entity.path);
      if (bytes == null) {
        missing.add('Carina file `$name` — the saved file was missing.');
        continue;
      }
      if (files.containsKey(name)) continue;
      files[name] = bytes;
      carinaNames.add(name);
    }
  }
  if (carinaNames.isNotEmpty) {
    present.add(
      'Carina captures: ${carinaNames.length} file(s) '
      '(${carinaNames.join(', ')})',
    );
  }

  final firmware = _firmwareSummary(input.bridges);
  if (firmware == null) {
    missing.add('Firmware version (FF16) — ${_firmwareReason(input.bridges)}');
  } else {
    present.add('Firmware version (FF16): $firmware');
  }

  final mtu = _mtuSummary(input.bridges);
  if (mtu == null) {
    missing.add('MTU — the link did not report one.');
  } else {
    present.add('MTU: $mtu');
  }

  final bench = input.benchRun;
  if (bench != null) {
    present.add(
      'Guided bench run: ${bench.done} done, ${bench.skipped} skipped, '
      '${bench.failed} failed (${bench.steps.length} steps)',
    );
  }

  final environment = input.deviceEnvironment;
  if (environment == null) {
    missing.add(
      'Device environment — the USB/display/XR probe did not run for this '
      'export.',
    );
  } else if (environment.status != DeviceEnvironmentProbeStatus.ok) {
    missing.add(
      'Device environment — ${_environmentProbeStatus(environment)}; '
      '`device_environment.json` records the failure.',
    );
  } else {
    present.add(
      '`device_environment.json` — ${environment.usbDevices.length} USB '
      'device(s), ${environment.externalDisplays.length} external display(s), '
      '${environment.xrFeatures.length} XR feature(s)',
    );
  }

  final manifest = _manifest(input);
  final readme = _readme(input, present: present, missing: missing);
  final diagnostics = const JsonEncoder.withIndent('  ').convert({
    'format': 'wmr-test-bundle/1',
    'generated_at': input.now.toUtc().toIso8601String(),
    'app': {
      'name': 'wmr_companion_app',
      'version': input.appVersion,
      'commit': input.appCommit,
    },
    'device': {'phone': input.phone, 'android': input.androidVersion},
    'stream': {
      'mode': input.streamMode,
      if (input.streamFault != null) 'fault': input.streamFault,
      if (input.rawStats != null) 'raw': input.rawStats,
      if (input.decodedStats != null) 'decoded': input.decodedStats,
    },
    'bridges': [for (final bridge in input.bridges) bridge.toJson()],
    if (bench != null) 'bench': bench.toJson(),
    'bench_mode': input.benchRun?.mode,
    'tracking_runtime': input.benchRuntime,
    'app_commit': input.appCommit,
    'firmware_sha': input.firmwareSha,
    'ble_fallback': input.wifiFallback,
    'active_leg': input.activeLeg,
    'ble_fallback_state': input.bleFallbackState,
    'ble_fallback_candidate_count': input.bleFallbackCandidateCount,
    'ble_fallback_reason': input.bleFallbackReason,
    'link_timeline': input.linkTimeline,
    'hand_tracking_diagnostics': input.handTrackingDiagnostics.toJson(),
    'stick': {
      'dead_zone': input.stickSettings.config.deadZone,
      'learn_centre': input.stickSettings.config.learn,
      'centres': [
        for (final centre in input.stickSettings.centres)
          centre == null ? null : [centre[0], centre[1]],
      ],
    },
    if (input.poseCaptures.isNotEmpty)
      'pose_captures': [
        for (final capture in input.poseCaptures) capture.toJson(),
      ],
  });

  final archive = Archive();
  void addText(String name, String text) {
    final bytes = utf8.encode(text);
    archive.addFile(ArchiveFile(name, bytes.length, bytes));
  }

  addText('manifest.md', manifest);
  addText('README.md', '$readme\n');
  addText('diagnostics.json', '$diagnostics\n');
  if (environment != null) {
    addText(
      'device_environment.json',
      '${const JsonEncoder.withIndent('  ').convert(environment.toJson())}\n',
    );
  }
  for (final entry in files.entries) {
    archive.addFile(ArchiveFile(entry.key, entry.value.length, entry.value));
  }

  await File(path).writeAsBytes(ZipEncoder().encodeBytes(archive), flush: true);
  return TestBundle(
    path: path,
    fileName: fileName,
    present: present,
    missing: missing,
  );
}

Future<List<int>?> _read(String path) async {
  try {
    return await File(path).readAsBytes();
  } on FileSystemException {
    return null;
  }
}

String _baseName(String path) => path.split(RegExp(r'[\\/]')).last;

/// The archive name the task fixes for one pose capture.
String poseCaptureName(PoseCaptureFile pose) => poseCaptureFileName(
  runtime: pose.runtime,
  hand: pose.hand,
  segment: pose.segment,
  run: pose.run,
);

String _two(int value) => value.toString().padLeft(2, '0');

String _date(DateTime now) => '${now.year}${_two(now.month)}${_two(now.day)}';

String? _firmwareSummary(List<BundleBridge> bridges) {
  final values = <String>[];
  for (final bridge in bridges) {
    final value = _firmwareValue(bridge);
    if (value == null) continue;
    values.add(bridges.length == 1 ? value : '${bridge.id}: $value');
  }
  return values.isEmpty ? null : values.join('; ');
}

String? _firmwareValue(BundleBridge bridge) {
  if (bridge.firmwareMalformed) return 'malformed (FF16 present)';
  if (bridge.firmwareVersion != null) return bridge.firmwareVersion;
  return null;
}

String _firmwareReason(List<BundleBridge> bridges) {
  if (bridges.isEmpty) return 'not connected, so no FF16 read happened.';
  if (bridges.any((b) => b.firmwareMalformed)) {
    return 'the FF16 value was present but did not decode.';
  }
  if (bridges.any((b) => b.firmwareFeaturePresent)) {
    return 'the bridge did not return a usable FF16 value.';
  }
  if (bridges.any((b) => b.firmwareUnavailable)) {
    return 'the FF16 read was unavailable (service discovery failed).';
  }
  return 'FF16 had not been read yet (older firmware or a pending read).';
}

String _environmentProbeStatus(DeviceEnvironmentSnapshot environment) {
  final reason = environment.reason == null ? '' : ' (${environment.reason})';
  final detail = environment.detail == null ? '' : ': ${environment.detail}';
  return 'probe ${environment.status.wireName}$reason$detail';
}

String? _mtuSummary(List<BundleBridge> bridges) {
  final values = <String>[];
  for (final bridge in bridges) {
    if (bridge.mtu == null) continue;
    values.add(
      bridges.length == 1 ? '${bridge.mtu}' : '${bridge.id}: ${bridge.mtu}',
    );
  }
  return values.isEmpty ? null : values.join('; ');
}

String _manifest(TestBundleInput input) {
  final environment = input.deviceEnvironment;
  final environmentSummary = environment == null
      ? 'not probed'
      : environment.status == DeviceEnvironmentProbeStatus.ok
      ? '${environment.usbDevices.length} USB device(s), '
            '${environment.externalDisplays.length} external display(s), '
            '${environment.xrFeatures.length} XR feature(s)'
      : _environmentProbeStatus(environment);
  final buffer = StringBuffer()
    ..writeln('# WMR external test bundle')
    ..writeln()
    ..writeln('- Date: ${input.now.toIso8601String()}')
    ..writeln('- Phone: ${input.phone}')
    ..writeln('- Android: ${input.androidVersion}')
    ..writeln(
      '- Firmware: ${_firmwareSummary(input.bridges) ?? _firmwareReason(input.bridges)}',
    )
    ..writeln('- MTU: ${_mtuSummary(input.bridges) ?? 'not reported'}')
    ..writeln('- App: WMR Companion ${input.appVersion}')
    ..writeln('- App commit: ${input.appCommit}')
    ..writeln('- Bridges: ${input.bridges.length}')
    ..writeln('- Firmware SHA: ${input.firmwareSha ?? 'none (no bridge)'}')
    ..writeln('- Bench mode: ${input.benchRun?.mode ?? 'not selected'}')
    ..writeln('- Tracking runtime: ${input.benchRuntime ?? 'none'}')
    ..writeln('- Device environment: $environmentSummary')
    ..writeln();
  final bench = input.benchRun;
  if (bench != null) {
    buffer
      ..writeln('## Guided bench run')
      ..writeln();
    for (final step in bench.steps) {
      final note = step.detail ?? step.summary;
      buffer.writeln(
        '- ${step.id}: ${step.status}'
        '${note == null ? '' : ' — $note'}',
      );
    }
    buffer.writeln();
  }
  final poseSegments = _poseSegments(bench);
  if (poseSegments.isNotEmpty) {
    final first = poseSegments.first;
    final poseData = _poseStepData(bench);
    final plan = poseData?['plan'];
    buffer
      ..writeln('## 6DoF pose captures')
      ..writeln()
      ..writeln('- Runtime: ${first['runtime'] ?? 'unknown'}')
      ..writeln('- App commit: ${first['app_commit'] ?? input.appCommit}')
      ..writeln(
        '- Firmware SHA: ${first['firmware_sha'] ?? 'none (no bridge)'}',
      )
      ..writeln(
        '- Corpus plan: ${plan ?? '1 run per motion class across alternating '
                'hands, each run 15-20 s, sampled at the anchor rate'}',
      )
      ..writeln(
        '- Occlusion runs are diagnostic only: filter-spec rev 4 section 8 '
        'has no acceptance bar for that class.',
      )
      ..writeln()
      ..writeln(
        '| File | Hand | Segment | Run | Status | Samples '
        '| Anchor Hz | Anchor % | headRelative % | Speed gate '
        '| Speed cm/s | Reason |',
      )
      ..writeln('|---|---|---|---|---:|---:|---:|---:|---:|---|---:|---|');
    for (final segment in poseSegments) {
      final file = segment['file'] as String?;
      final rate = segment['anchor_rate_hz'];
      final gate = segment['speed_gate'];
      final gateData = gate is Map ? gate : null;
      final speedKey = gateData != null && gateData['speed_metric'] == 'peak'
          ? 'peak_speed_mps'
          : 'median_speed_mps';
      final speed = gateData?[speedKey];
      buffer.writeln(
        '| ${file == null ? '—' : _baseName(file)} '
        '| ${segment['hand'] ?? '—'} '
        '| ${segment['segment'] ?? '—'} '
        '| ${segment['run'] ?? 1} '
        '| ${segment['status'] ?? '—'} '
        '| ${segment['samples'] ?? '—'} '
        '| ${rate is num ? rate.toStringAsFixed(1) : '—'} '
        '| ${_percent(segment['hand_anchor_fraction'])} '
        '| ${_percent(segment['head_relative_fraction'])} '
        '| ${gateData?['status'] ?? '—'} '
        '| ${speed is num ? (speed * 100).toStringAsFixed(1) : '—'} '
        '| ${segment['reason'] ?? '—'} |',
      );
    }
    buffer.writeln();
  }
  buffer.writeln(
    'Generated by the Export test bundle or Run guided bench action on '
    'the Connect screen.',
  );
  return buffer.toString();
}

String _percent(Object? fraction) =>
    fraction is num ? '${(fraction * 100).toStringAsFixed(1)}%' : '—';

/// Segment rows from a pose step, or an empty list when the run had none.
List<Map<String, Object?>> _poseSegments(BenchBundleRun? bench) {
  final segments = _poseStepData(bench)?['segments'];
  if (segments is! List) return const [];
  return [
    for (final segment in segments)
      if (segment is Map)
        {for (final entry in segment.entries) '${entry.key}': entry.value},
  ];
}

/// Data of the pose step, which also carries the corpus plan.
Map<String, Object?>? _poseStepData(BenchBundleRun? bench) {
  if (bench == null) return null;
  for (final step in bench.steps) {
    if (step.id != 'pose_capture') continue;
    return step.data;
  }
  return null;
}

/// Every Carina output directory the bench recorded, in step order.
List<String> _carinaDirectories(BenchBundleRun? bench) {
  if (bench == null) return const [];
  final seen = <String>{};
  final paths = <String>[];
  for (final step in bench.steps) {
    if (step.id != 'carina_leds' &&
        step.id != 'carina_checkerboard' &&
        step.id != 'carina_pose') {
      continue;
    }
    final directories = step.data['directories'];
    if (directories is! List) continue;
    for (final value in directories) {
      if (value is String && seen.add(value)) paths.add(value);
    }
  }
  return paths;
}

String _readme(
  TestBundleInput input, {
  required List<String> present,
  required List<String> missing,
}) {
  final buffer = StringBuffer()
    ..writeln('# WMR external test bundle')
    ..writeln()
    ..writeln(
      'Generated ${input.now.toIso8601String()} by WMR Companion '
      '${input.appVersion} on ${input.phone} (${input.androidVersion}).',
    )
    ..writeln()
    ..writeln('## Present')
    ..writeln();
  for (final item in present) {
    buffer.writeln('- $item');
  }
  buffer
    ..writeln()
    ..writeln('## Missing')
    ..writeln();
  if (missing.isEmpty) {
    buffer.writeln('- (none)');
  } else {
    for (final item in missing) {
      buffer.writeln('- $item');
    }
  }
  return buffer.toString();
}
