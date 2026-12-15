import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:vector_math/vector_math_64.dart';
import 'package:wmr_tracking/wmr_tracking.dart';

import '../../services/test_bundle.dart';
import '../debug/debug_providers.dart';
import '../debug/pose_recording_store.dart';

/// One guided 6DoF pose segment, from `filter-spec` rev 4 section 8.
///
/// The five corpus classes are the scored rows (still, drifting, slow, medium,
/// fast). [occlusion] is the diagnostic row section 8 also asks for; it has no
/// acceptance bar, so it is recorded once outside the scored corpus.
enum PoseSegment {
  still(
    'still',
    'Hold still',
    Duration(seconds: 15),
    'Rest the hand or controller with your forearm braced on a table and keep '
        'it still; the run repeats this hold until the timer ends.',
  ),
  drifting(
    'drifting',
    'Held, drifting',
    Duration(seconds: 15),
    'Hold as if you were aiming, and let your hand wander at 10-50 cm/s (about '
        '10-50 cm per second), not a slow drift; the run repeats this until '
        'the timer ends.',
  ),
  slowPan(
    'slow_pan',
    'Slow pan',
    Duration(seconds: 18),
    'Move your hand 30 cm sideways over 3 s, then back. Keep your body still. '
        'Repeat until the timer ends.',
  ),
  mediumPan(
    'medium_pan',
    'Medium pan',
    Duration(seconds: 15),
    'Move your hand 50 cm sideways in 1 s, then back. Keep your body still. '
        'Keep repeating until the timer ends.',
  ),
  fastFlick(
    'fast_flick',
    'Fast flick',
    Duration(seconds: 20),
    'Flick your hand 45 cm in 0.3 s, pause, then bring it back. Keep your body '
        'still. Repeat until the timer ends.',
  ),
  occlusion(
    'occlusion',
    'Occlusion (diagnostic)',
    Duration(seconds: 15),
    'Move as if aiming. Hide the hand from the sensors for a second or two, '
        'bring it back, and repeat. This run only measures reacquisition gaps; '
        'it has no acceptance bar.',
  );

  const PoseSegment(this.id, this.title, this.defaultDuration, this.prompt);

  /// Manifest and file-name key.
  final String id;

  /// Short title for the step screen.
  final String title;

  /// One cycle of the path, or the whole diagnostic run for [occlusion].
  ///
  /// The run itself repeats this cycle until the plan's minimum run duration is
  /// reached; see [BenchPosePlan.cyclesFor].
  final Duration defaultDuration;

  /// Plain-language instruction; the hand is prepended on screen.
  final String prompt;

  bool get isDiagnostic => this == occlusion;

  /// The section 8 speed gate for this cell, or null for the occlusion
  /// diagnostic, which has no acceptance bar.
  SpeedGateCell? get speedGateCell => switch (this) {
    PoseSegment.still => SpeedGateCell.still,
    PoseSegment.drifting => SpeedGateCell.drifting,
    PoseSegment.slowPan => SpeedGateCell.slowPan,
    PoseSegment.mediumPan => SpeedGateCell.mediumPan,
    PoseSegment.fastFlick => SpeedGateCell.fastFlick,
    PoseSegment.occlusion => null,
  };
}

/// The five motion classes the tuner scores. Occlusion is diagnostic only.
const List<PoseSegment> poseCorpus = [
  PoseSegment.still,
  PoseSegment.drifting,
  PoseSegment.slowPan,
  PoseSegment.mediumPan,
  PoseSegment.fastFlick,
];

/// One hand/segment/run cell, in the order the wizard runs them.
class BenchPoseSpec {
  const BenchPoseSpec(this.hand, this.segment, {this.run = 1});

  final int hand;
  final PoseSegment segment;

  /// Run index within this hand/class, starting at 1.
  final int run;

  bool get diagnostic => segment.isDiagnostic;

  /// Stable identity for resume progress and tests.
  String get key => '$hand:${segment.id}:$run';

  String get handName => hand == 0 ? 'LEFT' : 'RIGHT';
}

/// How much of the filter-spec section 8 corpus one guided run records.
///
/// The default is the 6-run fatigue-limited protocol: one run per scored
/// motion class plus one diagnostic occlusion run, alternating hands, with
/// 15-20 s per run (98 s in total). [BenchPosePlan.full] keeps the section 8
/// schedule for lab captures. The counts and durations are runtime
/// parameters, not constants in the recorder: tests override the provider
/// with a shorter plan.
class BenchPosePlan {
  const BenchPosePlan({
    this.runsPerClass = 1,
    this.minRunDuration = const Duration(seconds: 15),
    this.occlusionRuns = 1,
    this.alternateHands = true,
  });

  /// Section 8's lab schedule: four runs per motion class per hand at 30 s.
  const BenchPosePlan.full()
    : runsPerClass = 4,
      minRunDuration = const Duration(seconds: 30),
      occlusionRuns = 1,
      alternateHands = false;

  /// Runs per scored motion class.
  final int runsPerClass;

  /// Shortest run the plan asks for; each segment repeats its cycle until the
  /// run reaches it.
  final Duration minRunDuration;

  /// Diagnostic occlusion runs; section 8 gives occlusion no bar.
  final int occlusionRuns;

  /// Whether the default 6-run protocol alternates hands instead of recording
  /// every class on both hands.
  final bool alternateHands;

  /// How many nominal cycles make a run at least [minRunDuration] long.
  int cyclesFor(PoseSegment segment) {
    final cycleUs = segment.defaultDuration.inMicroseconds;
    if (cycleUs <= 0) return 1;
    final cycles = (minRunDuration.inMicroseconds / cycleUs).ceil();
    return cycles < 1 ? 1 : cycles;
  }

  List<BenchPoseSpec> get sequence {
    if (!alternateHands) {
      return [
        for (var hand = 0; hand < 2; hand++) ...[
          for (final segment in poseCorpus)
            for (var run = 1; run <= runsPerClass; run++)
              BenchPoseSpec(hand, segment, run: run),
          for (var run = 1; run <= occlusionRuns; run++)
            BenchPoseSpec(hand, PoseSegment.occlusion, run: run),
        ],
      ];
    }
    final specs = <BenchPoseSpec>[];
    var index = 0;
    for (var run = 1; run <= runsPerClass; run++) {
      for (final segment in poseCorpus) {
        specs.add(BenchPoseSpec(index.isEven ? 0 : 1, segment, run: run));
        index++;
      }
    }
    for (var run = 1; run <= occlusionRuns; run++) {
      specs.add(
        BenchPoseSpec(index.isEven ? 0 : 1, PoseSegment.occlusion, run: run),
      );
      index++;
    }
    return specs;
  }

  /// Written into the resume file so a changed plan starts a fresh corpus.
  ///
  /// The `x2` hand multiplier is only part of the full schedule; the short
  /// protocol records its five scored runs on alternating hands.
  String get signature =>
      '${alternateHands ? 'short' : 'full'}:'
      '${runsPerClass}x${poseCorpus.length}${alternateHands ? '' : 'x2'}'
      '+${occlusionRuns}occlusion@${minRunDuration.inMilliseconds}ms';
}

final benchPosePlanProvider = Provider<BenchPosePlan>(
  (ref) => const BenchPosePlan(),
);

final benchPoseSequenceProvider = Provider<List<BenchPoseSpec>>(
  (ref) => ref.watch(benchPosePlanProvider).sequence,
);

/// The default six alternating-hand runs: five scored motion classes plus one
/// diagnostic occlusion run.
final List<BenchPoseSpec> benchPoseSequence = const BenchPosePlan().sequence;

/// Whether the active tracking source can feed the pose recorder.
class BenchPoseAvailability {
  const BenchPoseAvailability.available(this.runtime)
    : available = true,
      reason = null;

  const BenchPoseAvailability.unavailable(this.reason)
    : available = false,
      runtime = null;

  final bool available;

  /// `androidXr`, `viture` or `xreal`, when [available].
  final String? runtime;

  /// Why the step is not offered; null when it is.
  final String? reason;

  /// The gate: only a running vendor source that reports hand joints.
  factory BenchPoseAvailability.fromSelection(
    DebugTrackingSelection selection,
  ) {
    const supported = {
      DebugTrackingSource.auto,
      DebugTrackingSource.androidXr,
      DebugTrackingSource.viture,
      DebugTrackingSource.xreal,
    };
    if (!supported.contains(selection.choice)) {
      return const BenchPoseAvailability.unavailable(
        'unavailable: no 6DoF hand-tracking source',
      );
    }
    final source = selection.attachment.value?.source;
    if (source == null || !source.capabilities.hasHandTracking) {
      return const BenchPoseAvailability.unavailable(
        'unavailable: no 6DoF hand-tracking source',
      );
    }
    // Auto detection attaches a concrete vendor source, so capture file names
    // use its runtime rather than the "auto" choice.
    final runtime = selection.choice == DebugTrackingSource.auto
        ? source.vendor.name
        : selection.choice.name;
    return BenchPoseAvailability.available(runtime);
  }
}

final benchPoseAvailabilityProvider = Provider<BenchPoseAvailability>((ref) {
  return BenchPoseAvailability.fromSelection(
    ref.watch(debugTrackingSourceProvider),
  );
});

/// What one recorded run produced.
class PoseCaptureResult {
  const PoseCaptureResult({
    required this.runtime,
    required this.path,
    required this.samples,
    required this.seconds,
    required this.run,
    required this.anchorRateHz,
    required this.provenance,
    this.sourceShare,
    this.diagnostics = const {},
    this.speedGate,
  });

  final String runtime;
  final String path;
  final int samples;
  final int seconds;
  final int run;

  /// Measured rate of unique anchor samples in the file, or null for a single
  /// sample.
  final double? anchorRateHz;

  /// Share of fused samples positioned by the hand anchor and by the
  /// `headRelative` fallback, or null when no fused pose was recorded.
  final PoseSourceShare? sourceShare;

  final Map<String, Object?> provenance;

  /// Occlusion-only counters: gaps in the hand anchor and the worst one.
  final Map<String, Object?> diagnostics;

  /// The section 8 linear-speed gate for this cell, or null when a recorder
  /// does not evaluate one.
  final SpeedGateResult? speedGate;
}

/// Thrown when the tester skips a segment while it is recording.
class PoseSegmentCancelled implements Exception {
  const PoseSegmentCancelled();

  @override
  String toString() => 'skipped by tester';
}

/// The recorder seam: the wizard talks to this, tests replace it.
abstract interface class BenchPoseRecorder {
  String get runtime;

  /// Records one run. Completing [cancel] stops the recording early; the
  /// caller then gets a [PoseSegmentCancelled] and nothing is saved.
  Future<PoseCaptureResult> record({
    required int hand,
    required PoseSegment segment,
    required Duration duration,
    int run = 1,
    Future<void>? cancel,
  });
}

/// Records the tracking source's own frames, one sample per new anchor, so a
/// corpus file is sampled at the anchor rate rather than the 30 Hz viewer tick.
///
/// The vendor relays carry only their own `time_ns`, so every sample is
/// stamped on the host clock with a [SourceClockAligner], exactly as the debug
/// viewer does. Without that the file would sit on the vendor epoch and
/// `PoseCapture.fromRecording` would inherit the wrong clock.
class RealBenchPoseRecorder implements BenchPoseRecorder {
  RealBenchPoseRecorder({
    required this.ref,
    required this.store,
    required this.runtime,
    this.appCommit = 'unknown',
    this.firmwareSha,
    this.hostClock,
    this.controllerOrientation,
  });

  final Ref ref;
  final PoseRecordingStore store;

  @override
  final String runtime;

  /// The app build that recorded the corpus file.
  final String appCommit;

  /// The firmware short SHA, when a bridge was attached.
  final String? firmwareSha;

  /// Arrival clock for the [SourceClockAligner]; tests inject a fixed one.
  /// Defaults to a [Stopwatch] started when a segment begins.
  final HostClock? hostClock;

  /// Controller IMU orientation per hand (0 left, 1 right), or null when no
  /// controller stream is attached. The recorder fuses it with the tracking
  /// frame so a capture keeps the poses the viewer would show, not just the
  /// 6DoF anchors.
  final Quaternion Function(int hand)? controllerOrientation;

  @override
  Future<PoseCaptureResult> record({
    required int hand,
    required PoseSegment segment,
    required Duration duration,
    int run = 1,
    Future<void>? cancel,
  }) async {
    final selection = ref.read(debugTrackingSourceProvider);
    final source = selection.attachment.value?.source;
    if (source == null || !source.capabilities.hasHandTracking) {
      throw StateError('unavailable: no 6DoF hand-tracking source');
    }

    final builder = PoseRecordingBuilder();
    final clock = Stopwatch()..start();
    final hostNowNs = hostClock ?? () => clock.elapsed.inMicroseconds * 1000;
    final aligner = SourceClockAligner();
    final controllerOrientation = this.controllerOrientation;
    final fuser = controllerOrientation == null ? null : SixDofFuser();
    var lastSourceNs = -1;
    int? firstPresentNs;
    var lastPresentNs = 0;
    var presentSamples = 0;
    bool? wasPresent;
    int? absentSinceUs;
    var gapCount = 0;
    var occludedSamples = 0;
    var maxGapUs = 0;

    void capture(TrackingFrame frame) {
      final sourceNs = frame.timeNs;
      if (sourceNs <= lastSourceNs) return;
      lastSourceNs = sourceNs;
      final time = aligner.align(
        sourceTimeNs: sourceNs,
        hostTimeNs: hostNowNs(),
      );
      final stamped = frame.withHostTime(time);
      final fuserState = fuser;
      if (fuserState != null) fuserState.onTrackingFrame(stamped);
      ControllerPose? poseFor(TrackedHand tracked, int index) {
        if (fuserState == null || controllerOrientation == null) return null;
        return fuserState.update(
          hand: tracked,
          orientation: controllerOrientation(index),
          hostTimeNs: time,
        );
      }

      if (!builder.add(
        hostTimeNs: time,
        left: poseFor(TrackedHand.left, 0),
        right: poseFor(TrackedHand.right, 1),
        tracking: stamped,
      )) {
        return;
      }

      // Occlusion diagnostics: a gap starts when a previously tracked anchor
      // disappears and ends when it comes back. Section 8 has no bar for it.
      final present = _anchorPresent(frame, hand);
      final timeUs = time ~/ 1000;
      if (present) {
        // The anchor rate counts anchor-present samples only; absent frames
        // are still written so the occlusion gap stays measurable.
        presentSamples++;
        firstPresentNs ??= time;
        lastPresentNs = time;
        if (wasPresent == false && absentSinceUs != null) {
          gapCount++;
          final gapUs = timeUs - absentSinceUs!;
          if (gapUs > maxGapUs) maxGapUs = gapUs;
        }
        wasPresent = true;
        absentSinceUs = null;
      } else {
        occludedSamples++;
        if (wasPresent == true) absentSinceUs = timeUs;
        wasPresent = false;
      }
    }

    final sub = source.frames.listen(capture);
    var aborted = false;
    try {
      final stop = Completer<void>();
      if (cancel != null) {
        unawaited(
          cancel.then((_) {
            if (!stop.isCompleted) stop.complete();
          }),
        );
      }
      await Future.any([Future<void>.delayed(duration), stop.future]);
      aborted = cancel != null && stop.isCompleted;
    } finally {
      await sub.cancel();
    }
    if (aborted) throw const PoseSegmentCancelled();

    final samples = builder.length;
    if (samples == 0) {
      throw StateError(
        'No pose samples arrived for ${_handName(hand)} ${segment.id}.',
      );
    }

    final spanNs = presentSamples < 2 ? 0 : lastPresentNs - firstPresentNs!;
    final rate = presentSamples < 2 || spanNs <= 0
        ? null
        : (presentSamples - 1) * 1000000000 / spanNs;
    final diagnostics = <String, Object?>{
      'occlusion_gaps': gapCount,
      'occluded_samples': occludedSamples,
      'max_occlusion_ms': maxGapUs == 0 ? null : (maxGapUs / 1000).round(),
    };
    final provenance = <String, Object?>{
      'kind': 'hardware',
      'runtime': runtime,
      'app_commit': appCommit,
      'firmware_sha': firmwareSha,
      'anchor_rate_hz': rate,
      'run_index': run,
      'hand': _handName(hand),
      'motion': segment.id,
      'seconds': duration.inSeconds,
      if (segment.isDiagnostic) 'diagnostics': diagnostics,
    };
    final recording = builder.build(provenance: provenance);
    final gateCell = segment.speedGateCell;
    final speedGate = gateCell == null
        ? null
        : const SpeedGateEvaluator().evaluateRecording(
            recording,
            hand: hand == 0 ? TrackedHand.left : TrackedHand.right,
            cell: gateCell,
          );
    final file = await store.save(
      recording,
      DateTime.now(),
      name: poseCaptureFileName(
        runtime: runtime,
        hand: _handName(hand).toLowerCase(),
        segment: segment.id,
        run: run,
      ),
    );
    return PoseCaptureResult(
      runtime: runtime,
      path: file.path,
      samples: samples,
      seconds: duration.inSeconds,
      run: run,
      anchorRateHz: rate,
      provenance: provenance,
      sourceShare: PoseSourceShare.fromRecording(
        recording,
        hand: hand == 0 ? TrackedHand.left : TrackedHand.right,
      ),
      diagnostics: diagnostics,
      speedGate: speedGate,
    );
  }

  static bool _anchorPresent(TrackingFrame frame, int hand) {
    final tracked = hand == 0 ? TrackedHand.left : TrackedHand.right;
    final controller = frame.controller(tracked);
    if (controller != null && controller.isTracked) return true;
    final anchor = frame.hand(tracked)?.controllerAnchor;
    return anchor != null && anchor.isTracked;
  }

  static String _handName(int hand) => hand == 0 ? 'LEFT' : 'RIGHT';
}
