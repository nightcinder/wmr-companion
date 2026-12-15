import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:vector_math/vector_math_64.dart' as vm;
import 'package:wmr_companion/wmr_companion.dart' show CompositeBleTransport;
import 'package:wmr_companion_ui/wmr_companion_ui.dart';
import 'package:wmr_core/ble/fake_wmr_bridge.dart';
import 'package:wmr_core/domain/hand_pipeline.dart';
import 'package:wmr_core/domain/orientation.dart';
import 'package:wmr_core/protocol/firmware_version.dart';
import 'package:wmr_core/services/controller_service.dart';
import 'package:wmr_tracking/wmr_tracking.dart';

import '../../services/imu_recording.dart';
import '../../services/test_bundle.dart';
import '../connect/connect_providers.dart';
import '../gamepad/gamepad_screen.dart';
import 'config_panel.dart';
import 'controller_panel.dart';
import 'debug_providers.dart';
import 'pose_recorder_panel.dart';
import 'stream_settings.dart';
import 'tracking_source_banner.dart';

const _handNames = ['LEFT', 'RIGHT'];

/// The ModeState of [source]'s service, current value first.
final modeStateProvider = StreamProvider.family<ModeState, DebugSource>((
  ref,
  source,
) {
  final service = ref.watch(controllerServiceProvider(source));
  if (service == null) return const Stream.empty();
  // Subscribe before reading the current value, so a change in between is
  // not lost.
  final out = StreamController<ModeState>();
  final sub = service.modeChanges.listen(out.add);
  out.add(service.modeState);
  ref.onDispose(() {
    unawaited(sub.cancel());
    unawaited(out.close());
  });
  return out.stream;
});

class DebugScreen extends ConsumerWidget {
  const DebugScreen({super.key, this.source = DebugSource.real});

  final DebugSource source;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final mode = ref.watch(streamModeProvider);
    final decoded = mode.carriesRecords;
    final synthetic = !decoded && source == DebugSource.fake;
    final hand = ref.watch(selectedHandProvider);
    final view = decoded ? ref.watch(decodedViewProvider(source)).value : null;
    final modeState = decoded || source == DebugSource.real
        ? ref.watch(modeStateProvider(source)).value
        : null;
    final link = ref.watch(linkStatusProvider(source)).value;
    final bridges =
        ref.watch(bridgeLinksProvider(source)).value ??
        const <BridgeLinkSnapshot>[];
    final transportKinds = <String, BridgeTransportKind>{
      if (source == DebugSource.fake)
        fakeBridgeDeviceId: BridgeTransportKind.ble,
      ...ref.watch(bridgeTransportKindsProvider),
    };
    final wifiLeg = ref.watch(activeWifiLegProvider);
    final linkTransport = source == DebugSource.fake
        ? null
        : ref.watch(realLinkTransportProvider);
    final linkDeviceId = source == DebugSource.fake
        ? null
        : ref.watch(realDeviceProvider).deviceId;
    final linkTimeline =
        linkTransport is CompositeBleTransport && linkDeviceId != null
        ? linkTransport.linkTimelineFor(linkDeviceId)
        : null;
    final linkClockUs = linkTransport?.clock.nowUs ?? 0;

    final raw = decoded
        ? view?.orientation ?? vm.Quaternion.identity()
        : synthetic
        ? ref.watch(orientationProvider).value ?? vm.Quaternion.identity()
        : vm.Quaternion.identity();
    final yawOffset = ref.watch(yawOffsetProvider);
    final q = synthetic ? removeYaw(raw, yawOffset) : raw;
    final euler = eulerFromQuaternion(q);
    final poses = ref.watch(debugPosesProvider(source)).value;
    final trackedHand = hand == 0 ? TrackedHand.left : TrackedHand.right;
    final viewerPose = poses?.forHand(hand);
    // The synthetic viewer pose carries the same yaw offset as the numbers
    // above; the poses stream has no yaw offset of its own.
    final selectedPose = synthetic
        ? ControllerPose(
            hand: trackedHand,
            hostTimeNs: viewerPose?.hostTimeNs ?? 1,
            orientation: q,
            position: viewerPose?.position,
            source: viewerPose?.source ?? ControllerPoseSource.orientationOnly,
            confidence: viewerPose?.confidence ?? TrackingConfidence.none,
            frameAgeNs: viewerPose?.frameAgeNs,
          )
        : viewerPose ??
              ControllerPose(hand: trackedHand, hostTimeNs: 1, orientation: q);
    final theme = Theme.of(context);
    final mono = theme.textTheme.bodyMedium?.copyWith(
      fontFamily: 'monospace',
      fontFeatures: const [FontFeature.tabularFigures()],
    );

    return Scaffold(
      appBar: AppBar(
        title: const Text('Debug: 3DoF'),
        actions: [
          IconButton(
            tooltip: 'Gamepad mapping',
            icon: const Icon(Icons.sports_esports),
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) => GamepadScreen(source: source),
              ),
            ),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Text(_note(mode), style: theme.textTheme.bodySmall),
          const SizedBox(height: 8),
          StreamModeSelector(mode: mode, onChanged: (m) => _setMode(ref, m)),
          if (modeState?.fault != null) ...[
            const SizedBox(height: 8),
            ModeFaultBanner(modeState!.fault!),
          ],
          if (decoded) ...[
            const SizedBox(height: 8),
            SegmentedButton<int>(
              segments: [
                for (var h = 0; h < _handNames.length; h++)
                  ButtonSegment(value: h, label: Text(_handNames[h])),
              ],
              selected: {hand},
              onSelectionChanged: (s) =>
                  ref.read(selectedHandProvider.notifier).set(s.first),
            ),
          ],
          const SizedBox(height: 8),
          const TrackingSourceBanner(),
          SizedBox(
            height: 320,
            child: ControllerPoseView(
              pose: selectedPose,
              head: poses?.head,
              style: mono,
            ),
          ),
          PoseReadout(poses: poses, style: mono),
          HandTrackingStatsView(
            diagnostics: ref.watch(handTrackingDiagnosticsProvider),
            style: mono,
          ),
          Text(
            'q  w ${_f(q.w)}  x ${_f(q.x)}  y ${_f(q.y)}  z ${_f(q.z)}',
            style: mono,
          ),
          Text(
            'yaw ${_deg(euler.yawDeg)}  pitch ${_deg(euler.pitchDeg)}  '
            'roll ${_deg(euler.rollDeg)}',
            style: mono,
          ),
          const SizedBox(height: 8),
          PoseRecorderPanel(source: source),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              FilledButton.tonal(
                onPressed: () {
                  if (synthetic) {
                    ref.read(yawOffsetProvider.notifier).zeroAt(raw);
                  } else if (decoded) {
                    ref.read(controllerServiceProvider(source))?.resetYaw(hand);
                    // The IMU yaw just changed, so drop the fallback offsets
                    // learned under the old heading.
                    ref
                        .read(debugFuserProvider(source))
                        ?.resetYaw(hand: trackedHand);
                  }
                },
                child: const Text('Reset orientation'),
              ),
              if (decoded)
                FilledButton.tonal(
                  onPressed: () => ref
                      .read(controllerServiceProvider(source))
                      ?.recalibrate(hand),
                  child: const Text('Recalibrate gyro bias'),
                ),
              if (decoded)
                FilledButton.tonal(
                  onPressed: () => ref
                      .read(controllerServiceProvider(source))
                      ?.recentreStick(hand),
                  child: const Text('Re-centre stick'),
                ),
            ],
          ),
          const SizedBox(height: 16),
          Text('Stream', style: theme.textTheme.titleMedium),
          BridgeLinkTable(
            bridges,
            style: mono,
            transportKinds: transportKinds,
            wifiLeg: wifiLeg,
          ),
          if (linkTimeline != null)
            LinkSwitchRow(
              timeline: linkTimeline,
              nowUs: linkClockUs,
              style: mono,
            ),
          const SizedBox(height: 8),
          BridgeFirmwareView(bridges, style: mono),
          if (decoded)
            if (view == null)
              const Text('Waiting for the decoded stream...')
            else
              DecodedStatsView(
                view.stats,
                selectedHand: hand,
                style: mono,
                link: link,
                transportKinds: transportKinds,
                wifiLeg: wifiLeg,
              )
          else
            _rawStats(ref, mono),
          const SizedBox(height: 16),
          // FF17 is ESP32-only: on a Wi-Fi (Pi) bridge the panel could only
          // report a misleading "old firmware" error and dead buttons.
          if (transportKinds[source == DebugSource.fake
                  ? fakeBridgeDeviceId
                  : ref.watch(realDeviceProvider).deviceId] !=
              BridgeTransportKind.wifi)
            ControllerPanel(
              transport: source == DebugSource.fake
                  ? ref.watch(transportProvider)
                  : ref.watch(realLinkTransportProvider),
              deviceId: source == DebugSource.fake
                  ? fakeBridgeDeviceId
                  : ref.watch(realDeviceProvider).deviceId,
              onStatus: (status) {
                final service = ref.read(controllerServiceProvider(source));
                if (service == null) return;
                for (var h = 0; h < status.hands.length; h++) {
                  service.setControllerModel(h, status.hands[h].model);
                }
                if (source == DebugSource.real) {
                  final id = ref.read(realDeviceProvider).deviceId;
                  if (id != null) {
                    ref
                        .read(imuRecordingProvider.notifier)
                        .recordControllerStatus(id, status);
                  }
                }
              },
            ),
          const SizedBox(height: 16),
          ConfigPanel(
            key: ValueKey('${source.name}$hand'),
            transport: source == DebugSource.fake
                ? ref.watch(transportProvider)
                : ref.watch(realLinkTransportProvider),
            deviceId: source == DebugSource.fake
                ? fakeBridgeDeviceId
                : ref.watch(realDeviceProvider).deviceId,
            hand: hand,
          ),
          const SizedBox(height: 8),
          const AxisSettingsPanel(),
        ],
      ),
    );
  }

  Widget _rawStats(WidgetRef ref, TextStyle? mono) {
    if (source == DebugSource.real) {
      final stats = ref.watch(realDeviceProvider).stats;
      return stats == null
          ? const Text('Not connected.')
          : StatsTable(stats, style: mono);
    }
    return switch (ref.watch(streamStatsProvider)) {
      AsyncData(:final value) => StatsTable(value, style: mono),
      AsyncError(:final error) => Text('Error: $error'),
      _ => const Text('Connecting...'),
    };
  }

  Future<void> _setMode(WidgetRef ref, StreamMode m) async {
    if (source == DebugSource.real) {
      await ref.read(realDeviceProvider.notifier).setStreamMode(m);
      return;
    }
    ref.read(streamModeProvider.notifier).set(m);
    await ref.read(controllerServiceProvider(source))?.setMode(m);
  }

  String _note(StreamMode mode) {
    final where = source == DebugSource.fake
        ? 'the fake bridge'
        : 'the real bridge';
    if (mode.carriesRecords) {
      final from = mode == StreamMode.batched
          ? 'FF12 records batched on FF14'
          : 'FF12 decoded records';
      return 'Fused orientation from the $from of $where '
          '(gyro + accelerometer only). Yaw drifts: there is no '
          'magnetometer, use Reset orientation to re-zero it. The gyro bias '
          'is taken from the first stationary second, so hold the '
          'controller still after connecting. Not verified on hardware.';
    }
    return source == DebugSource.fake
        ? 'Synthetic orientation: the raw FF11 stream carries no IMU values '
              'the app decodes. Select Decoded FF12 to fuse the fake '
              "bridge's FF12 records instead."
        : 'Raw FF11 mode: no orientation. Select Decoded FF12.';
  }

  static String _f(double v) => v.toStringAsFixed(3).padLeft(6);
  static String _deg(double v) => '${v.toStringAsFixed(1).padLeft(6)}°';
}

/// Position in metres and the position source for each hand.
class PoseReadout extends StatelessWidget {
  const PoseReadout({super.key, required this.poses, this.style});

  final DebugPoses? poses;
  final TextStyle? style;

  static String _metres(double value) {
    final text = value.toStringAsFixed(3);
    return text == '-0.000' ? '0.000' : text;
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (var index = 0; index < _handNames.length; index++)
          Text(_line(_handNames[index], poses?.forHand(index)), style: style),
      ],
    );
  }

  static String _line(String name, ControllerPose? pose) {
    final position = pose?.position;
    final positionText = position == null
        ? 'position none'
        : 'position ${_metres(position.x)}, ${_metres(position.y)}, '
              '${_metres(position.z)} m';
    return '$name  $positionText  source ${pose?.source.name ?? 'waiting'}';
  }
}

/// Live Unity relay rate, longest gap and per-hand presence over the window
/// the debug viewer and the attached tracking source have observed.
class HandTrackingStatsView extends StatelessWidget {
  const HandTrackingStatsView({
    super.key,
    required this.diagnostics,
    this.style,
  });

  final HandTrackingDiagnostics diagnostics;
  final TextStyle? style;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(_relayLine(diagnostics), style: style),
        Text(_handsLine(diagnostics), style: style),
        if (diagnostics.poseSourceCounts.isNotEmpty)
          Text(_sourcesLine(diagnostics), style: style),
      ],
    );
  }

  static String _relayLine(HandTrackingDiagnostics d) {
    if (d.frameCount == 0) return 'relay no frames';
    final hz = d.effectiveHz;
    final gap = d.maxGapMs;
    return 'relay ${hz == null ? '—' : hz.toStringAsFixed(1)} Hz  '
        'frames ${d.frameCount}  '
        'gap ${gap == null ? '—' : gap.toStringAsFixed(1)} ms';
  }

  static String _handsLine(HandTrackingDiagnostics d) =>
      'LEFT present ${_percent(d.leftHandPresenceRatio)}  '
      'RIGHT present ${_percent(d.rightHandPresenceRatio)}';

  static String _sourcesLine(HandTrackingDiagnostics d) =>
      'sources '
      '${[for (final source in ControllerPoseSource.values)
        if (d.poseSourceCounts[source] != null) '${source.name} ${d.poseSourceCounts[source]}'].join(', ')}';

  static String _percent(double? ratio) =>
      ratio == null ? '—' : '${(ratio * 100).toStringAsFixed(0)}%';
}

/// Raw FF11, decoded FF12 or batched FF14. The app listens to one at a
/// time.
class StreamModeSelector extends StatelessWidget {
  const StreamModeSelector({
    super.key,
    required this.mode,
    required this.onChanged,
    this.enabled = true,
  });

  final StreamMode mode;
  final ValueChanged<StreamMode> onChanged;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    return SegmentedButton<StreamMode>(
      segments: [
        ButtonSegment(
          value: StreamMode.raw,
          label: const Text('Raw FF11'),
          enabled: enabled,
        ),
        ButtonSegment(
          value: StreamMode.decoded,
          label: const Text('Decoded FF12'),
          enabled: enabled,
        ),
        ButtonSegment(
          value: StreamMode.batched,
          label: const Text('Batched FF14'),
          enabled: enabled,
        ),
      ],
      selected: {mode},
      onSelectionChanged: (s) => onChanged(s.first),
    );
  }
}

/// A stream-mode failure, in words. Never hidden.
class ModeFaultBanner extends StatelessWidget {
  const ModeFaultBanner(this.fault, {super.key});

  final ModeFault fault;

  static String title(ModeFaultKind kind) => switch (kind) {
    ModeFaultKind.otherStreamActive =>
      'The bridge refused: another stream is still enabled (ATT 0x80)',
    ModeFaultKind.enableFailed => 'Could not enable the stream',
    ModeFaultKind.disableFailed =>
      'Could not turn the previous stream off, so nothing was switched',
    ModeFaultKind.mtuTooSmall => 'ATT MTU too small for this stream',
  };

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.all(8),
      color: scheme.errorContainer,
      child: Text(
        '${title(fault.kind)}\n${fault.message}',
        style: TextStyle(color: scheme.onErrorContainer),
      ),
    );
  }
}

/// One row per bridge: link parameters and the rate/loss of each hand it
/// feeds. The id is the transport device id.
class BridgeLinkTable extends StatelessWidget {
  const BridgeLinkTable(
    this.bridges, {
    super.key,
    this.style,
    this.transportKinds = const {},
    this.wifiLeg,
  });

  final List<BridgeLinkSnapshot> bridges;
  final TextStyle? style;

  /// Link kind by bridge id, from `bridgeTransportKindsProvider`. Empty in
  /// tests that do not care; a known kind prefixes the row with its label.
  final Map<String, BridgeTransportKind> transportKinds;

  /// Active leg of an opt-in TCP/BLE composite link; null for a plain Wi-Fi
  /// link. A legacy label is kept when kind or leg is unknown.
  final WifiLinkLeg? wifiLeg;

  static String _pct(double v) => '${(v * 100).toStringAsFixed(1)}%';

  static String _hand(BridgeLinkSnapshot bridge, int hand) {
    final label = hand == 0 ? 'L' : 'R';
    final rate = bridge.rateHz[hand];
    final loss = bridge.loss[hand];
    if (rate == 0 && loss == null) return '$label -';
    return '$label ${rate.toStringAsFixed(1)}/s '
        '${loss == null ? '-' : _pct(loss)}';
  }

  @override
  Widget build(BuildContext context) {
    if (bridges.isEmpty) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final bridge in bridges) ...[
          Text(
            '${_kindLabel(bridge.bridgeId)}${bridge.bridgeId}  '
            '${bridge.mode.name}  '
            'MTU ${bridge.mtu ?? '-'}  '
            'RSSI ${bridge.rssi == null ? 'n/a' : '${bridge.rssi} dBm'}  '
            '${_hand(bridge, 0)}  ${_hand(bridge, 1)}',
            style: style,
          ),
          if (bridge.stalled && bridge.silentFor != null)
            Text(
              '${_kindLabel(bridge.bridgeId)}${bridge.bridgeId}: no data for '
              '${(bridge.silentFor!.inMilliseconds / 1000).toStringAsFixed(1)} s',
              style: (style ?? const TextStyle()).copyWith(
                color: Theme.of(context).colorScheme.error,
              ),
            ),
        ],
      ],
    );
  }

  String _kindLabel(String bridgeId) {
    final kind = transportKinds[bridgeId];
    return kind == null ? '' : '${kind.labelWithLeg(wifiLeg)}  ';
  }
}

/// The "Last link switch" row: which way the composite link's most recent
/// leg switch moved, how long ago it landed, and how long each recovery
/// step took. A failover also prints the step-4 takeover it produced: the
/// first BLE record minus the last TCP record.
///
/// [timeline] is the composite transport's link-switch timeline
/// (`CompositeBleTransport.linkTimelineFor`): one `<mark>_us` entry per
/// mark, in microseconds on the transport's monotonic clock. The row is
/// rendered only for a link the composite carries; a route whose switches
/// have not landed yet says so.
class LinkSwitchRow extends StatelessWidget {
  const LinkSwitchRow({
    super.key,
    required this.timeline,
    required this.nowUs,
    this.style,
  });

  /// Marks of the most recent link switch, as the composite recorded them.
  final Map<String, Object?> timeline;

  /// The transport clock's current value, for the "how long ago" prefix.
  final int nowUs;

  final TextStyle? style;

  @override
  Widget build(BuildContext context) {
    return Text(label(timeline, nowUs), style: style);
  }

  static int? _mark(Map<String, Object?> timeline, String key) =>
      timeline[key] is int ? timeline[key] as int : null;

  /// `later - earlier` in ms, or `—` before either mark landed.
  static String _delta(int? later, int? earlier) =>
      later == null || earlier == null
      ? '—'
      : '${((later - earlier) / 1000).toStringAsFixed(1)} ms';

  /// The stall gap, or `—` when this failover has no stall mark of its own:
  /// a loss remembered while a switch held the route leaves the older
  /// episode's stall, which predates the TCP records that followed it.
  static String _stallDelta(int? stall, int? lastTcp) =>
      stall == null || lastTcp == null || stall <= lastTcp
      ? '—'
      : '${((stall - lastTcp) / 1000).toStringAsFixed(1)} ms';

  /// The step-4 takeover: the first BLE record minus the last TCP record,
  /// the figure the bench gates at 2500 ms. `n/a` — not `—` — while either
  /// mark is missing: the takeover is a gate figure, so a run without it
  /// records the absence instead of reading as a mark still pending.
  static String _takeover(int? firstBle, int? lastTcp) =>
      firstBle == null || lastTcp == null
      ? 'n/a'
      : '${((firstBle - lastTcp) / 1000).toStringAsFixed(1)} ms';

  static String _ago(int us) {
    final seconds = us / 1e6;
    if (seconds < 1) return '${(us / 1000).toStringAsFixed(0)} ms ago';
    if (seconds < 60) return '${seconds.toStringAsFixed(1)} s ago';
    return '${(seconds / 60).toStringAsFixed(1)} min ago';
  }

  /// The row text. Only a switch that landed is shown: a failover counts
  /// once its route became active on BLE, a dial back to TCP (an upgrade,
  /// or a BLE-drop recovery) once its first TCP record arrived, and the
  /// later landing wins. A failover that began from a loss remembered
  /// while a switch held the route has no stall of its own: its older
  /// mark predates the records that followed it, and renders as `—`. Its
  /// takeover is still computable, from the first BLE record and the last
  /// TCP record, so the row prints it either way.
  static String label(Map<String, Object?> timeline, int nowUs) {
    final lastTcp = _mark(timeline, 'last_tcp_record_us');
    final stall = _mark(timeline, 'stall_detected_us');
    final failoverBegin = _mark(timeline, 'failover_begin_us');
    final failoverEnd = _mark(timeline, 'failover_end_us');
    final firstBle = _mark(timeline, 'first_ble_record_us');
    final dialStart = _mark(timeline, 'upgrade_dial_start_us');
    final dialEnd = _mark(timeline, 'upgrade_dial_end_us');
    final firstTcp = _mark(timeline, 'first_tcp_record_us');

    if (failoverEnd != null &&
        (dialEnd == null || firstTcp == null || failoverEnd >= dialEnd)) {
      return 'Last link switch ${_ago(nowUs - failoverEnd)}  '
          'TCP→BLE  stall +${_stallDelta(stall, lastTcp)}  '
          'failover ${_delta(failoverEnd, failoverBegin)}  '
          'first BLE +${_delta(firstBle, failoverEnd)}  '
          'takeover ${_takeover(firstBle, lastTcp)}';
    }
    if (firstTcp != null && dialEnd != null) {
      return 'Last link switch ${_ago(nowUs - dialEnd)}  '
          'BLE→TCP  dial ${_delta(dialEnd, dialStart)}  '
          'first TCP +${_delta(firstTcp, dialEnd)}';
    }
    return 'Last link switch none yet';
  }
}

/// The FF16 firmware string and the FF11-FF17 feature matrix of each bridge.
///
/// Every state is explicit: a bridge without FF16 is older firmware, a value
/// that did not decode is malformed, and a protocol that has not arrived yet
/// is still being read. Nothing here issues a BLE read; the service reads
/// FF16 once after connect.
class BridgeFirmwareView extends StatelessWidget {
  const BridgeFirmwareView(this.bridges, {super.key, this.style});

  final List<BridgeLinkSnapshot> bridges;
  final TextStyle? style;

  static String versionLabel(
    WmrProtocolVersion? protocol, {
    bool unavailable = false,
  }) {
    if (protocol == null) {
      return unavailable
          ? 'firmware n/a (discovery failed)'
          : 'firmware reading...';
    }
    if (protocol.firmwareVersionMalformed) {
      return 'firmware malformed (FF16 present)';
    }
    if (!protocol.hasFirmwareVersion) {
      return protocol.features.firmwareVersion
          ? 'firmware n/a (FF16 read failed)'
          : 'firmware n/a (no FF16, older firmware)';
    }
    return 'firmware ${protocol.firmwareVersion}';
  }

  static String featuresLabel(WmrBridgeFeatures features) => [
    'FF11${features.rawStream ? '+' : '-'}',
    'FF12${features.decodedStream ? '+' : '-'}',
    'FF13${features.configBlock ? '+' : '-'}',
    'FF14${features.batchedStream ? '+' : '-'}',
    'FF15${features.echo ? '+' : '-'}',
    'FF16${features.firmwareVersion ? '+' : '-'}',
    'FF17${features.controllerControl ? '+' : '-'}',
  ].join(' ');

  @override
  Widget build(BuildContext context) {
    if (bridges.isEmpty) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final bridge in bridges)
          Text(
            '${bridge.bridgeId}  '
            '${versionLabel(bridge.protocol, unavailable: bridge.protocolUnavailable)}  '
            '${featuresLabel(bridge.protocol?.features ?? WmrBridgeFeatures.none)}',
            style: style,
          ),
      ],
    );
  }
}

class DecodedStatsView extends StatelessWidget {
  const DecodedStatsView(
    this.stats, {
    super.key,
    required this.selectedHand,
    this.style,
    this.link,
    this.transportKinds = const {},
    this.wifiLeg,
  });

  final DecodedStats stats;
  final int selectedHand;
  final TextStyle? style;

  /// BLE link state and parameters, when the debug screen has a transport.
  final LinkStatus? link;

  /// Link kind by bridge id, for the per-bridge rows.
  final Map<String, BridgeTransportKind> transportKinds;

  /// Active leg of an opt-in TCP/BLE composite link, when one is in use.
  final WifiLinkLeg? wifiLeg;

  static String _ms(double s) => (s * 1000).toStringAsFixed(2);
  static String _sgn(double v) => '${v >= 0 ? '+' : ''}${v.toStringAsFixed(4)}';
  static String _pct(double v) => '${(v * 100).toStringAsFixed(1)}%';

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _link(),
        for (var h = 0; h < stats.hands.length; h++)
          ..._hand(h, stats.hands[h]),
        if (stats.byBridge.isNotEmpty) ...[
          const SizedBox(height: 6),
          Text('By bridge', style: style),
          for (final bridge in stats.byBridge.entries)
            Text(_bridgeRow(bridge.key, bridge.value), style: style),
        ],
        Text(
          'parse errors  length ${stats.wrongLength}  '
          'version ${stats.unknownVersion}  hand ${stats.badHand}',
          style: style,
        ),
        if (stats.batches > 0 || stats.batchErrors > 0)
          Text(
            'FF14 batches ${stats.batches}  '
            'mean ${stats.batchMean?.toStringAsFixed(2) ?? '-'}  '
            'max ${stats.batchMax}  rejected ${stats.batchErrors}',
            style: style,
          ),
      ],
    );
  }

  Widget _link() {
    final l = link;
    if (l == null) return Text('link n/a', style: style);
    final parts = <String>[
      'link ${l.state?.name ?? 'n/a'}',
      'RSSI ${l.info?.rssi == null ? 'n/a' : '${l.info!.rssi} dBm'}',
    ];
    final mtu = l.info?.mtu;
    if (mtu != null) parts.add('MTU $mtu');
    final interval = l.info?.connectionIntervalUs;
    if (interval != null) {
      parts.add('${(interval / 1000).toStringAsFixed(1)} ms');
    }
    final phy = l.info?.phy;
    if (phy != null) parts.add('PHY $phy');
    return Text(parts.join('  '), style: style);
  }

  String _bridgeRow(String bridgeId, DecodedStats bridge) {
    final kind = transportKinds[bridgeId];
    final parts = <String>[
      '${kind == null ? '' : '${kind.labelWithLeg(wifiLeg)}  '}'
          'bridge $bridgeId',
    ];
    for (var h = 0; h < bridge.hands.length; h++) {
      final s = bridge.hands[h];
      if (s.records == 0 && s.missingFromTicks == 0) continue;
      parts.add(
        '${_handNames[h]} ${s.records} rx  '
        '${s.rateHz.toStringAsFixed(1)} Hz  '
        'loss ${_pct(s.cumulativeLoss)}',
      );
    }
    if (parts.length == 1) parts.add('no records');
    return parts.join('  ');
  }

  List<Widget> _hand(int h, DecodedHandStats s) {
    final mark = h == selectedHand ? '*' : ' ';
    final bias = s.biasCalibrated
        ? 'calibrated'
        : 'calibrating ${(s.biasProgress * 100).round()}%';
    final ratio = s.tickClockRatio;
    return [
      Padding(
        padding: const EdgeInsets.only(top: 6),
        child: Text(
          '$mark${_handNames[h].padRight(5)} records ${s.records}  '
          'rate ${s.rateHz.toStringAsFixed(1)} Hz  '
          'seq ${s.lastSequence ?? '-'}',
          style: style,
        ),
      ),
      Text(
        '  seq gaps ${s.sequenceGaps}  missing (ticks) ${s.missingFromTicks}  '
        'out of order ${s.outOfOrder}',
        style: style,
      ),
      Text(
        '  loss ${_pct(s.cumulativeLoss)} cumulative  '
        '${s.windowLoss == null ? '-' : _pct(s.windowLoss!.loss)} last 5 s',
        style: style,
      ),
      Text(
        '  nominal period ${s.periodTicks == null ? '-' : '${(s.periodTicks! * 1e-4).toStringAsFixed(2)} ms (${s.periodTicks} ticks)'}',
        style: style,
      ),
      Text(
        '  dt p50 ${_ms(s.dt.p50)} ms  p95 ${_ms(s.dt.p95)} ms  '
        'max ${_ms(s.dt.max)} ms',
        style: style,
      ),
      Text(
        '  gyro bias x ${_sgn(s.bias[0])} y ${_sgn(s.bias[1])} '
        'z ${_sgn(s.bias[2])} rad/s ($bias)',
        style: style,
      ),
      Text(
        '  stick centre x ${_sgn(s.stickCentre[0])} y ${_sgn(s.stickCentre[1])} '
        '(${s.stickLearned ? 'learned/set ${s.stickCentreUpdates}x' : 'not set'})  '
        'out x ${_sgn(s.stick[0])} y ${_sgn(s.stick[1])}',
        style: style,
      ),
      Text(
        '  tick discontinuities ${s.discontinuities}  '
        'dt > 100 ms skipped ${s.largeDtSkips}  '
        'tick/clock ${ratio == null ? '-' : ratio.toStringAsFixed(3)}',
        style: style,
      ),
    ];
  }
}

/// Filter choice and the axis table with per-axis flips. A backwards axis is
/// one toggle, no rebuild.
class AxisSettingsPanel extends ConsumerWidget {
  const AxisSettingsPanel({super.key});

  static const _axes = ['X', 'Y', 'Z'];

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final mapping = ref.watch(axisMappingProvider);
    final notifier = ref.read(axisMappingProvider.notifier);
    final filter = ref.watch(filterKindProvider);
    final tuning = ref.watch(filterTuningProvider);
    final tuningNotifier = ref.read(filterTuningProvider.notifier);
    final stickConfig = ref.watch(stickConfigProvider);
    final stickNotifier = ref.read(stickSettingsProvider.notifier);
    final theme = Theme.of(context);
    return ExpansionTile(
      title: const Text('Debug settings'),
      tilePadding: EdgeInsets.zero,
      childrenPadding: EdgeInsets.zero,
      expandedCrossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SegmentedButton<FilterKind>(
          segments: const [
            ButtonSegment(value: FilterKind.madgwick, label: Text('Madgwick')),
            ButtonSegment(value: FilterKind.mahony, label: Text('Mahony')),
          ],
          selected: {filter},
          onSelectionChanged: (s) =>
              ref.read(filterKindProvider.notifier).set(s.first),
        ),
        const SizedBox(height: 8),
        if (filter == FilterKind.madgwick) ...[
          Text('Madgwick Beta ${tuning.beta.toStringAsFixed(2)}'),
          Slider(
            key: const ValueKey('madgwick-beta-slider'),
            value: tuning.beta,
            min: madgwickBetaMin,
            max: madgwickBetaMax,
            divisions: 19,
            onChanged: tuningNotifier.setBeta,
          ),
          Text(
            'Higher beta trusts the gyro less and gravity more: faster tilt '
            'recovery, but linear acceleration leaks into the estimate.',
            style: theme.textTheme.bodySmall,
          ),
        ] else ...[
          Text('Mahony Kp ${tuning.mahonyKp.toStringAsFixed(2)}'),
          Slider(
            key: const ValueKey('mahony-kp-slider'),
            value: tuning.mahonyKp,
            min: mahonyKpMin,
            max: mahonyKpMax,
            divisions: 50,
            onChanged: tuningNotifier.setMahonyKp,
          ),
          Text('Mahony Ki ${tuning.mahonyKi.toStringAsFixed(2)}'),
          Slider(
            key: const ValueKey('mahony-ki-slider'),
            value: tuning.mahonyKi,
            min: mahonyKiMin,
            max: mahonyKiMax,
            divisions: 100,
            onChanged: tuningNotifier.setMahonyKi,
          ),
          Text(
            'Kp pulls toward gravity; Ki estimates a constant gyro bias. The '
            'pipeline already estimates bias, so Ki starts at zero.',
            style: theme.textTheme.bodySmall,
          ),
        ],
        const SizedBox(height: 8),
        Text(
          'Sensor to view axes: ${mapping.toString()}',
          style: theme.textTheme.bodyMedium?.copyWith(fontFamily: 'monospace'),
        ),
        Text(
          'Default from raw captures (X right, Y up, Z toward you); the sign '
          'of the vertical axis is unverified.',
          style: theme.textTheme.bodySmall,
        ),
        const SizedBox(height: 8),
        const Text('Flip view axis (gyro and accel)'),
        Wrap(
          spacing: 8,
          children: [
            for (var i = 0; i < 3; i++)
              FilterChip(
                label: Text('Flip ${_axes[i]}'),
                selected: mapping.flip[i],
                onSelected: (v) => notifier.setFlip(i, v),
              ),
          ],
        ),
        const SizedBox(height: 8),
        const Text('Flip rotation sense (gyro only)'),
        Wrap(
          spacing: 8,
          children: [
            for (var i = 0; i < 3; i++)
              FilterChip(
                label: Text('Gyro ${_axes[i]}'),
                selected: mapping.gyroFlip[i],
                onSelected: (v) => notifier.setGyroFlip(i, v),
              ),
          ],
        ),
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton(
            onPressed: notifier.reset,
            child: const Text('Reset to default table'),
          ),
        ),
        const SizedBox(height: 8),
        Text('Stick dead zone ${stickConfig.deadZone.toStringAsFixed(2)}'),
        Slider(
          value: stickConfig.deadZone,
          max: 0.3,
          divisions: 30,
          onChanged: stickNotifier.setDeadZone,
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('Learn stick rest centre'),
          subtitle: const Text(
            'Takes the stick position as centre after about 1 s still, inside '
            'a quarter of full scale, with the controller otherwise untouched.',
          ),
          value: stickConfig.learn,
          onChanged: stickNotifier.setLearn,
        ),
      ],
    );
  }
}

class StatsTable extends StatelessWidget {
  const StatsTable(this.stats, {super.key, this.style});

  final StreamStats stats;
  final TextStyle? style;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (var h = 0; h < stats.hands.length; h++)
          Text(
            '${_handNames[h].padRight(5)}  frames ${stats.hands[h].frames}  '
            'seq ${stats.hands[h].lastSequence ?? '-'}  '
            'gaps ${stats.hands[h].gaps}  '
            'incomplete ${stats.hands[h].incomplete}',
            style: style,
          ),
        if (stats.byBridge.isNotEmpty) ...[
          Text('By bridge', style: style),
          for (final bridge in stats.byBridge.entries)
            Text(
              '  ${bridge.key}  '
              '${[for (var h = 0; h < bridge.value.hands.length; h++) '${_handNames[h]} ${bridge.value.hands[h].frames} frames '
                    '${bridge.value.hands[h].gaps} gaps'].join('  ')}',
              style: style,
            ),
        ],
        Text('fragment errors ${stats.errors}', style: style),
      ],
    );
  }
}

/// FF12/FF14 counters for the Stream panel on the connect screen. Blank raw
/// FF11 counters there read as "no data" when a decoded stream is active.
class DecodedStreamTable extends StatelessWidget {
  const DecodedStreamTable(this.stats, {super.key, this.style});

  final DecodedStats stats;
  final TextStyle? style;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (var h = 0; h < stats.hands.length; h++)
          Text(
            '${_handNames[h].padRight(5)}  records ${stats.hands[h].records}  '
            'seq ${stats.hands[h].lastSequence ?? '-'}  '
            'gaps ${stats.hands[h].sequenceGaps}  '
            '${stats.hands[h].rateHz.toStringAsFixed(1)} Hz',
            style: style,
          ),
        if (stats.batches > 0 || stats.batchErrors > 0)
          Text(
            'batches ${stats.batches}  '
            'mean ${stats.batchMean?.toStringAsFixed(2) ?? '-'}  '
            'max ${stats.batchMax}  rejected ${stats.batchErrors}',
            style: style,
          ),
        Text('parse errors ${stats.parseErrors}', style: style),
      ],
    );
  }
}
