import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wmr_companion_app/services/test_bundle.dart';
import 'package:wmr_companion_app/services/test_bundle_export.dart';
import 'package:wmr_companion_app/ui/bench/bench_controller.dart';
import 'package:wmr_companion_app/ui/bench/bench_pose.dart';
import 'package:wmr_companion_app/ui/bench/bench_run.dart';
import 'package:wmr_companion_app/ui/bench/bench_screen.dart';
import 'package:wmr_companion_app/ui/debug/pose_recording_store.dart';
import 'package:wmr_companion_app/ui/debug/tracking_source_banner.dart';
import 'package:wmr_tracking_viture/wmr_tracking_viture.dart';

class _FakeSession implements BenchSession {
  _FakeSession({
    this.failing = const {},
    this.throwing = const {},
    this.failingSegments = const {},
    this.holdPose = false,
  });

  final Set<BenchStep> failing;
  final Set<BenchStep> throwing;
  final Set<PoseSegment> failingSegments;

  /// When true, a pose segment waits until it is cancelled, as the real
  /// recorder does while it collects samples.
  final bool holdPose;

  Future<BenchStepOutcome> _outcome(BenchStep step, String summary) async {
    if (throwing.contains(step)) throw StateError('${step.id} exploded');
    if (failing.contains(step)) {
      return BenchStepOutcome.failed('${step.id} failed');
    }
    return BenchStepOutcome.done(summary);
  }

  @override
  Future<BenchStepOutcome> deviceSummary() =>
      _outcome(BenchStep.deviceSummary, 'fake: 26 hand joints');

  @override
  Future<BenchStepOutcome> connect() =>
      _outcome(BenchStep.connect, '1 bridge: fake (MTU 185, raw)');

  @override
  Future<BenchStepOutcome> bothHands() =>
      _outcome(BenchStep.bothHands, 'Frames from LEFT and RIGHT');

  @override
  Future<BenchStepOutcome> firmwareConfig() =>
      _outcome(BenchStep.firmwareConfig, 'firmware read, config read');

  @override
  Future<BenchStepOutcome> still(int hand) => _outcome(
    hand == 0 ? BenchStep.stillLeft : BenchStep.stillRight,
    'still 80 frames',
  );

  @override
  Future<BenchStepOutcome> move(int hand) => _outcome(
    hand == 0 ? BenchStep.moveLeft : BenchStep.moveRight,
    'move 80 frames',
  );

  @override
  Future<BenchStepOutcome> poseSegment(
    int hand,
    PoseSegment segment,
    Duration duration, {
    int run = 1,
    Future<void>? cancel,
  }) async {
    if (holdPose) {
      final stop = Completer<bool>();
      if (cancel != null) {
        unawaited(
          cancel.then((_) {
            if (!stop.isCompleted) stop.complete(true);
          }),
        );
      }
      await stop.future;
      return BenchStepOutcome.failed(
        'skipped by tester',
        data: {
          'runtime': 'viture',
          'hand': hand == 0 ? 'LEFT' : 'RIGHT',
          'segment': segment.id,
          'run': run,
        },
      );
    }
    if (failingSegments.contains(segment)) {
      return BenchStepOutcome.failed(
        '${segment.id} failed',
        data: {
          'runtime': 'viture',
          'hand': hand == 0 ? 'LEFT' : 'RIGHT',
          'segment': segment.id,
          'run': run,
        },
      );
    }
    final passed = segment == PoseSegment.still;
    final gateCell = segment.speedGateCell;
    return BenchStepOutcome.done(
      '${hand == 0 ? 'LEFT' : 'RIGHT'} ${segment.id} run $run saved',
      data: {
        'runtime': 'viture',
        'hand': hand == 0 ? 'LEFT' : 'RIGHT',
        'segment': segment.id,
        'run': run,
        'file': '/tmp/${segment.id}.json',
        'samples': 30,
        if (gateCell != null)
          'speed_gate': {
            'cell': gateCell.name,
            'status': passed ? 'pass' : 'warning',
            'median_speed_mps': passed ? 0.008 : 0.04,
            'reason': passed
                ? '0.8 cm/s is in < 2 cm/s'
                : '4.0 cm/s is below 10-50 cm/s',
          },
      },
    );
  }

  @override
  Future<BenchStepOutcome> capture() =>
      _outcome(BenchStep.capture, '2400 frames saved');

  @override
  Future<BenchStepOutcome> latency() =>
      _outcome(BenchStep.latency, '8000 rows saved');

  @override
  Future<BenchStepOutcome> handTracking({
    required bool gripping,
    required Duration duration,
  }) => _outcome(
    gripping ? BenchStep.handGrip : BenchStep.handEmpty,
    gripping ? 'Grip dropout 2.0%' : 'Empty-hand baseline 29.0 Hz',
  );

  @override
  Future<BenchStepOutcome> carinaLeds() =>
      _outcome(BenchStep.carinaLeds, '4 LED captures saved');

  @override
  Future<BenchStepOutcome> carinaCheckerboard() =>
      _outcome(BenchStep.carinaCheckerboard, '10 captures saved');

  @override
  Future<BenchStepOutcome> carinaPose() =>
      _outcome(BenchStep.carinaPose, 'Pose 99.0 Hz');
}

class _FakeCarinaRunner implements CarinaCaptureRunner {
  @override
  Future<CarinaDiagnosticReport> capture({
    required Duration duration,
    required String outputDirectory,
  }) async => CarinaDiagnosticReport.fromJson(const {
    'schema': 'wmr.carina.diagnostics.v1',
    'ok': true,
    'pose': {'polls': 100, 'successes': 99, 'rateHz': 99.0, 'valid': true},
  });
}

void main() {
  TestBundle bundle() => const TestBundle(
    path: '/tmp/wmr-ext-20261029.zip',
    fileName: 'wmr-ext-20261029.zip',
    present: ['`manifest.md`'],
    missing: [],
  );

  Future<ProviderContainer> open(
    WidgetTester tester,
    BenchSession session, {
    BenchPoseAvailability pose = const BenchPoseAvailability.available(
      'viture',
    ),
    BenchMode mode = BenchMode.threeDofOnly,
    bool withCarina = true,
  }) async {
    // The detection banner adds a Simulated fallback; keep every control on
    // screen so the tests do not depend on a particular scroll position.
    tester.view.physicalSize = const Size(800, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final documents = Directory.systemTemp.createTempSync('bench_screen_docs');
    addTearDown(() => documents.deleteSync(recursive: true));
    final container = ProviderContainer(
      overrides: [
        benchSessionProvider.overrideWithValue(() async => session),
        benchPoseAvailabilityProvider.overrideWithValue(pose),
        poseRecordingStoreProvider.overrideWith(
          (ref) async => PoseRecordingStore(documents),
        ),
        if (withCarina)
          carinaCaptureProvider.overrideWithValue(_FakeCarinaRunner()),
        exportTestBundleProvider.overrideWithValue(
          ({BenchBundleRun? benchRun}) async => bundle(),
        ),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: BenchScreen()),
      ),
    );
    // initState runs the connect step after the first frame.
    await tester.pump();
    await tester.pump();
    if (mode != BenchMode.threeDofOnly) {
      container.read(benchControllerProvider.notifier).selectMode(mode);
      await tester.pump();
      await container.read(benchControllerProvider.notifier).runCurrent();
      await tester.pump();
      await tester.pump();
    }
    return container;
  }

  Future<void> tap(WidgetTester tester, String key) async {
    await tester.tap(find.byKey(Key(key)));
    await tester.pump();
    await tester.pump();
  }

  /// Runs or confirms steps until [target] is on screen.
  Future<void> walkTo(
    WidgetTester tester,
    ProviderContainer container,
    BenchStep target,
  ) async {
    for (var i = 0; i < 40; i++) {
      final state = container.read(benchControllerProvider);
      if (state.step == target) return;
      await tap(tester, state.step.isPrompt ? 'bench-confirm' : 'bench-start');
    }
    fail('did not reach ${target.id}');
  }

  testWidgets('the tracking-source banner is disabled once a run starts', (
    tester,
  ) async {
    await open(tester, _FakeSession());
    await tester.pump();
    TrackingSourceBanner banner() =>
        tester.widget<TrackingSourceBanner>(find.byType(TrackingSourceBanner));
    expect(banner().enabled, isTrue);

    await tap(tester, 'bench-start');
    expect(banner().enabled, isFalse);
  });

  testWidgets('the primary bench action takes the initial D-pad focus', (
    tester,
  ) async {
    await open(tester, _FakeSession());
    await tester.pump();
    final start = tester.widget<FilledButton>(
      find.byKey(const Key('bench-start')),
    );
    expect(start.focusNode?.hasFocus, isTrue);
  });

  testWidgets('D-pad order is the primary action, then the rest', (
    tester,
  ) async {
    await open(tester, _FakeSession());
    await tester.pump();
    expect(
      tester
          .widget<FilledButton>(find.byKey(const Key('bench-start')))
          .focusNode
          ?.hasFocus,
      isTrue,
    );

    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    final mode = tester.widget<OutlinedButton>(
      find.byKey(Key('bench-mode-${BenchMode.threeDofOnly.id}')),
    );
    expect(mode.focusNode?.hasFocus, isTrue);
  });

  testWidgets('the primary action keeps the focus when the step changes', (
    tester,
  ) async {
    final container = await open(tester, _FakeSession());
    await tester.pump();
    await tap(tester, 'bench-start');

    final next = container.read(benchControllerProvider);
    final key = next.step.isPrompt ? 'bench-confirm' : 'bench-start';
    expect(
      tester.widget<FilledButton>(find.byKey(Key(key))).focusNode?.hasFocus,
      isTrue,
    );
  });

  testWidgets('happy path: one step per screen through the bundle', (
    tester,
  ) async {
    final container = await open(
      tester,
      _FakeSession(),
      mode: BenchMode.combined,
    );

    expect(find.text('Step 2 of 18'), findsOneWidget);
    expect(find.text('Both hands seen'), findsWidgets);

    // Walk the measured steps, including all ten pose segments, until the
    // photo prompt.
    for (var i = 0; i < 30; i++) {
      if (container.read(benchControllerProvider).step == BenchStep.photo) {
        break;
      }
      await tap(tester, 'bench-start');
    }
    expect(find.text('Step 10 of 18'), findsOneWidget);
    expect(find.text('LED photo'), findsOneWidget);

    await tap(tester, 'bench-confirm');
    expect(find.text('Step 11 of 18'), findsOneWidget);
    await tap(tester, 'bench-confirm');
    expect(find.textContaining('Step 12 of 18'), findsOneWidget);

    // ONY-733 Gate 4, then the 6DoF corpus.
    await tap(tester, 'bench-start');
    await tap(tester, 'bench-start');
    for (var i = 0; i < benchPoseSequence.length; i++) {
      await tap(tester, 'bench-start');
    }
    expect(
      container
          .read(benchControllerProvider)
          .resultFor(BenchStep.poseCapture)
          .status,
      BenchStatus.done,
    );
    expect(find.text('Step 15 of 18'), findsOneWidget);

    // ONY-735: LED, checkerboard, head pose.
    await tap(tester, 'bench-start');
    await tap(tester, 'bench-start');
    await tap(tester, 'bench-start');
    expect(find.text('Step 18 of 18'), findsOneWidget);

    await tap(tester, 'bench-export');

    expect(find.textContaining('wmr-ext-20261029.zip'), findsWidgets);
    final state = container.read(benchControllerProvider);
    expect(state.bundlePath, '/tmp/wmr-ext-20261029.zip');
    for (final step in state.steps) {
      expect(state.resultFor(step).status, BenchStatus.done, reason: step.id);
    }
    final published = container.read(benchBundleProvider)!;
    expect(published.steps, hasLength(state.steps.length));
    expect(published.steps.every((s) => s.status == 'done'), isTrue);
    expect(published.steps.map((s) => s.id), state.steps.map((s) => s.id));
    expect(published.mode, 'combined');
  });

  testWidgets('a failed step is shown and can be skipped', (tester) async {
    final container = await open(
      tester,
      _FakeSession(failing: {BenchStep.firmwareConfig}),
    );

    await tap(tester, 'bench-start'); // both hands
    await tap(tester, 'bench-start'); // firmware and config
    expect(find.text('firmware_config failed'), findsOneWidget);
    expect(find.text('Retry'), findsOneWidget);

    await tap(tester, 'bench-skip');
    expect(find.text('Step 4 of 15'), findsOneWidget);

    final state = container.read(benchControllerProvider);
    expect(
      state.resultFor(BenchStep.firmwareConfig).status,
      BenchStatus.skipped,
    );
    final published = container.read(benchBundleProvider)!;
    final step = published.steps.firstWhere((s) => s.id == 'firmware_config');
    expect(step.status, 'skipped');
  });

  testWidgets('a throwing step becomes a failure without losing the screen', (
    tester,
  ) async {
    final container = await open(
      tester,
      _FakeSession(throwing: {BenchStep.bothHands}),
    );

    await tap(tester, 'bench-start');
    expect(find.textContaining('both_hands exploded'), findsOneWidget);
    expect(find.text('Step 2 of 15'), findsOneWidget);

    final state = container.read(benchControllerProvider);
    expect(state.resultFor(BenchStep.bothHands).status, BenchStatus.failed);
  });

  testWidgets('pose step is skipped when no hand-tracking source is active', (
    tester,
  ) async {
    final container = await open(
      tester,
      _FakeSession(),
      pose: const BenchPoseAvailability.unavailable(
        'unavailable: no 6DoF hand-tracking source',
      ),
      mode: BenchMode.combined,
      withCarina: false,
    );

    for (var i = 0; i < 10; i++) {
      if (container.read(benchControllerProvider).step == BenchStep.photo) {
        break;
      }
      await tap(tester, 'bench-start');
    }
    await tap(tester, 'bench-confirm');
    await tap(tester, 'bench-confirm');

    final state = container.read(benchControllerProvider);
    expect(state.step, BenchStep.export);
    final pose = state.resultFor(BenchStep.poseCapture);
    expect(pose.status, BenchStatus.skipped);
    expect(pose.summary, contains('unavailable: no 6DoF hand-tracking source'));
    final published = container.read(benchBundleProvider)!;
    expect(
      published.steps.firstWhere((step) => step.id == 'pose_capture').status,
      'skipped',
    );
  });

  testWidgets('the guided bench shows the last cell speed-gate verdict', (
    tester,
  ) async {
    final container = await open(
      tester,
      _FakeSession(),
      mode: BenchMode.combined,
      withCarina: false,
    );
    await walkTo(tester, container, BenchStep.poseCapture);

    await tap(tester, 'bench-start'); // still: pass
    expect(find.byKey(const Key('bench-pose-speed-gate')), findsOneWidget);
    expect(find.textContaining('Speed gate: pass'), findsOneWidget);
    expect(find.textContaining('0.8 cm/s is in < 2 cm/s'), findsOneWidget);

    await tap(tester, 'bench-start'); // drifting: warning
    expect(find.textContaining('Speed gate: warning'), findsOneWidget);
    expect(find.textContaining('4.0 cm/s is below 10-50 cm/s'), findsOneWidget);
  });

  testWidgets('skipping pose segments records them and continues', (
    tester,
  ) async {
    final container = await open(
      tester,
      _FakeSession(),
      mode: BenchMode.combined,
      withCarina: false,
    );
    await walkTo(tester, container, BenchStep.poseCapture);

    await tap(tester, 'bench-skip');
    var state = container.read(benchControllerProvider);
    expect(state.step, BenchStep.poseCapture);
    expect(state.poseSegment, 1);
    var step = container
        .read(benchBundleProvider)!
        .steps
        .firstWhere((s) => s.id == 'pose_capture');
    var segments = step.data['segments']! as List;
    expect(segments, hasLength(1));
    expect((segments.first as Map)['status'], 'skipped');
    expect((segments.first as Map)['reason'], 'skipped by tester');

    await tap(tester, 'bench-skip-remaining');
    state = container.read(benchControllerProvider);
    expect(state.step, BenchStep.export);
    expect(state.resultFor(BenchStep.poseCapture).status, BenchStatus.skipped);
    step = container
        .read(benchBundleProvider)!
        .steps
        .firstWhere((s) => s.id == 'pose_capture');
    expect(step.status, 'skipped');
    segments = step.data['segments']! as List;
    expect(segments, hasLength(benchPoseSequence.length));
    expect(
      segments.every((segment) => (segment as Map)['status'] == 'skipped'),
      isTrue,
    );
  });

  testWidgets('a segment already recording can be skipped', (tester) async {
    final container = await open(
      tester,
      _FakeSession(holdPose: true),
      mode: BenchMode.combined,
    );
    await walkTo(tester, container, BenchStep.poseCapture);
    await tap(tester, 'bench-start');
    expect(
      container.read(benchControllerProvider).current.status,
      BenchStatus.running,
    );
    expect(find.text('Skip segment'), findsOneWidget);
    expect(find.byKey(const Key('bench-live-gate-target')), findsOneWidget);
    expect(find.textContaining('Live target < 2 cm/s'), findsOneWidget);

    await tap(tester, 'bench-skip');
    await tester.pump();

    final state = container.read(benchControllerProvider);
    expect(state.step, BenchStep.poseCapture);
    expect(state.poseSegment, 1);
    final segments =
        container
                .read(benchBundleProvider)!
                .steps
                .firstWhere((s) => s.id == 'pose_capture')
                .data['segments']!
            as List;
    expect(segments, hasLength(1));
    expect((segments.first as Map)['status'], 'skipped');
    expect((segments.first as Map)['reason'], 'skipped by tester');
  });

  testWidgets('a failed segment is recorded skipped and the run continues', (
    tester,
  ) async {
    final container = await open(
      tester,
      _FakeSession(failingSegments: {PoseSegment.still}),
      mode: BenchMode.combined,
      withCarina: false,
    );
    await walkTo(tester, container, BenchStep.poseCapture);
    await tap(tester, 'bench-start'); // the failing still segment

    var state = container.read(benchControllerProvider);
    expect(state.step, BenchStep.poseCapture);
    expect(state.poseSegment, 1);
    var segments =
        container
                .read(benchBundleProvider)!
                .steps
                .firstWhere((s) => s.id == 'pose_capture')
                .data['segments']!
            as List;
    expect((segments.first as Map)['status'], 'skipped');
    expect((segments.first as Map)['reason'], 'still failed');

    for (var i = 1; i < benchPoseSequence.length; i++) {
      await tap(tester, 'bench-start');
    }
    state = container.read(benchControllerProvider);
    expect(state.step, BenchStep.export);
    expect(state.resultFor(BenchStep.poseCapture).status, BenchStatus.done);
    segments =
        container
                .read(benchBundleProvider)!
                .steps
                .firstWhere((s) => s.id == 'pose_capture')
                .data['segments']!
            as List;
    expect(segments, hasLength(benchPoseSequence.length));
    // The single still run fails; the other five classes are recorded.
    const stillRuns = 1;
    expect(
      segments.where((segment) => (segment as Map)['status'] == 'skipped'),
      hasLength(stillRuns),
    );
    expect(
      segments.where((segment) => (segment as Map)['status'] == 'done'),
      hasLength(benchPoseSequence.length - stillRuns),
    );
  });

  testWidgets('leaving the screen clears the run before a plain export', (
    tester,
  ) async {
    final container = await open(tester, _FakeSession());
    await tap(tester, 'bench-start');
    expect(container.read(benchBundleProvider), isNotNull);

    await tester.pumpWidget(const MaterialApp(home: SizedBox()));
    await tester.pump();

    expect(container.read(benchBundleProvider), isNull);
  });

  testWidgets('notes an unconnected session instead of crashing', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(800, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final container = ProviderContainer(
      overrides: [
        benchSessionProvider.overrideWithValue(() async => null),
        exportTestBundleProvider.overrideWithValue(
          ({BenchBundleRun? benchRun}) async => bundle(),
        ),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: BenchScreen()),
      ),
    );
    await tester.pump();
    await tester.pump();

    expect(find.text('Not connected to the bridge.'), findsOneWidget);
    expect(find.text('Retry'), findsOneWidget);
  });
}
