import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

import 'package:wmr_core/ble/ble_transport.dart';
import 'package:wmr_core/protocol/controller_control.dart';
import 'package:wmr_core/services/controller_control_client.dart';
import 'package:wmr_core/services/controller_service.dart';
import 'package:wmr_core/services/imu_log_files.dart';
import 'package:wmr_core/services/imu_log_format.dart';
import 'package:wmr_core/services/imu_log_recorder.dart';

import '../ui/connect/connect_providers.dart';
import '../ui/debug/stream_settings.dart';

typedef ImuLogSinkFactory = ImuLogSink Function(File file);

final imuLogStoreProvider = FutureProvider<ImuLogStore>((ref) async {
  final docs = await getApplicationDocumentsDirectory();
  return ImuLogStore(Directory('${docs.path}${Platform.pathSeparator}imu'));
});

/// Builds the sink for one `.wmrimu` file. Production uses [ImuLogFileSink];
/// tests override it to inject a memory or stalled sink.
final imuLogSinkFactoryProvider = Provider<ImuLogSinkFactory>(
  (ref) =>
      (file) => ImuLogFileSink(file),
);

/// Wall clock for `.wmrimu` filenames. Tests override it for deterministic
/// names.
final imuRecordingClockProvider = Provider<DateTime Function()>(
  (ref) => DateTime.now,
);

class ImuRecordingState {
  const ImuRecordingState({
    this.recording = false,
    this.busy = false,
    this.path,
    this.recordsWritten = 0,
    this.recordsDropped = 0,
    this.chunksRefused = 0,
    this.error,
    this.saved = const [],
  });

  final bool recording;
  final bool busy;
  final String? path;
  final int recordsWritten;
  final int recordsDropped;
  final int chunksRefused;
  final String? error;
  final List<SavedImuLog> saved;

  ImuRecordingState copyWith({
    bool? recording,
    bool? busy,
    String? path,
    int? recordsWritten,
    int? recordsDropped,
    int? chunksRefused,
    String? error,
    bool clearError = false,
    List<SavedImuLog>? saved,
  }) {
    return ImuRecordingState(
      recording: recording ?? this.recording,
      busy: busy ?? this.busy,
      path: path ?? this.path,
      recordsWritten: recordsWritten ?? this.recordsWritten,
      recordsDropped: recordsDropped ?? this.recordsDropped,
      chunksRefused: chunksRefused ?? this.chunksRefused,
      error: clearError ? null : (error ?? this.error),
      saved: saved ?? this.saved,
    );
  }
}

final imuRecordingProvider =
    NotifierProvider<ImuRecordingController, ImuRecordingState>(
      ImuRecordingController.new,
    );

/// Manages a session's raw `.wmrimu` recording using [ImuLogRecorder] and
/// [ImuLogFileSink] without blocking the stream receive path.
class ImuRecordingController extends Notifier<ImuRecordingState> {
  ImuLogRecorder? _recorder;
  ImuLogSink? _sink;
  MonotonicClock? _clock;
  Timer? _uiTimer;
  final List<StreamSubscription<ControllerStatusV2>> _statusSubs = [];
  final Map<String, List<bool>> _handConnected = {};

  @override
  ImuRecordingState build() {
    ref.listen<RealDeviceState>(realDeviceProvider, _onDeviceChanged);
    ref.listen<StreamMode>(streamModeProvider, (prev, next) {
      if (prev != next && _recorder != null) {
        unawaited(stop());
      }
    });
    ref.onDispose(() {
      _uiTimer?.cancel();
      _uiTimer = null;
      for (final sub in _statusSubs) {
        unawaited(sub.cancel());
      }
      _statusSubs.clear();
      final recorder = _recorder;
      _recorder = null;
      if (recorder != null && !recorder.isClosed) {
        final nowUs = _clock?.nowUs ?? 0;
        unawaited(recorder.close(receivedAtUs: nowUs));
      }
      _sink = null;
    });
    return const ImuRecordingState();
  }

  void _onDeviceChanged(RealDeviceState? prev, RealDeviceState next) {
    final recorder = _recorder;
    if (recorder == null || recorder.isClosed) return;

    if (prev != null && prev.connected && !next.connected) {
      unawaited(stop());
      return;
    }

    final bridgeId =
        next.deviceId ??
        (next.connectedDeviceIds.isNotEmpty
            ? next.connectedDeviceIds.first
            : null);
    if (bridgeId == null) return;

    final legChanged = prev?.wifiLeg != next.wifiLeg && next.wifiLeg != null;
    final transportChanged =
        prev != null &&
        prev.activeTransport != next.activeTransport &&
        next.connected;
    if (legChanged || transportChanged) {
      recorder.recordEvent(
        code: imuLogEventTransportSwitch,
        sourceDeviceId: bridgeId,
        hand: imuLogHandNone,
        receivedAtUs: _nowUs(),
      );
    }
  }

  int _nowUs() =>
      _clock?.nowUs ??
      ref.read(realDeviceProvider.notifier).transport.clock.nowUs;

  void _onStreamValue(
    Uint8List value,
    int receivedAtUs,
    String sourceDeviceId,
  ) {
    _recorder?.onStreamValue(value, receivedAtUs, sourceDeviceId);
  }

  /// Records `controller_connected` / `controller_disconnected` events when any
  /// hand's connection state changes.
  void recordControllerStatus(String bridgeId, ControllerStatusV2 status) {
    final recorder = _recorder;
    if (recorder == null || recorder.isClosed) return;
    final previous = _handConnected[bridgeId];
    final current = [for (final hand in status.hands) hand.connected];
    if (previous == null) {
      _handConnected[bridgeId] = current;
      return;
    }
    final count = current.length < previous.length
        ? current.length
        : previous.length;
    final atUs = _nowUs();
    for (var h = 0; h < count; h++) {
      if (previous[h] == current[h]) continue;
      recorder.recordEvent(
        code: current[h]
            ? imuLogEventControllerConnected
            : imuLogEventControllerDisconnected,
        sourceDeviceId: bridgeId,
        hand: h,
        receivedAtUs: atUs,
      );
    }
    _handConnected[bridgeId] = current;
  }

  Future<void> refreshSaved() async {
    final store = await ref.read(imuLogStoreProvider.future);
    if (!ref.mounted) return;
    state = state.copyWith(saved: store.list());
  }

  Future<void> start() async {
    if (state.recording || state.busy) return;
    final device = ref.read(realDeviceProvider);
    final mode = ref.read(streamModeProvider);
    if (!device.connected) {
      state = state.copyWith(error: 'Connect a bridge before recording.');
      return;
    }
    if (!mode.carriesRecords) {
      state = state.copyWith(
        error: 'Raw IMU recording requires Decoded (FF12) or Batched (FF14).',
      );
      return;
    }

    state = state.copyWith(busy: true, clearError: true);
    try {
      final store = await ref.read(imuLogStoreProvider.future);
      if (!ref.mounted) return;
      final now = ref.read(imuRecordingClockProvider)();
      final file = store.newFile(now);
      final sink = ref.read(imuLogSinkFactoryProvider)(file);
      final deviceNotifier = ref.read(realDeviceProvider.notifier);
      final clock =
          deviceNotifier.service?.transport.clock ??
          deviceNotifier.transport.clock;
      final startUs = clock.nowUs;
      final stream = mode == StreamMode.decoded ? 12 : 14;
      final mtu = device.status.mtu ?? 23;
      final recorder = ImuLogRecorder(
        sink: sink,
        stream: stream,
        mtu: mtu,
        startUs: startUs,
      );

      _recorder = recorder;
      _sink = sink;
      _clock = clock;
      _handConnected.clear();

      deviceNotifier.setStreamValueTap(_onStreamValue);
      _watchControllerStatus(
        deviceNotifier.transport,
        device.connectedDeviceIds,
        recorder,
      );

      _uiTimer?.cancel();
      _uiTimer = Timer.periodic(
        const Duration(milliseconds: 500),
        (_) => _syncStats(),
      );

      state = state.copyWith(
        recording: true,
        busy: false,
        path: file.path,
        recordsWritten: 0,
        recordsDropped: 0,
        chunksRefused: 0,
        clearError: true,
      );
    } catch (e) {
      if (!ref.mounted) return;
      state = state.copyWith(busy: false, error: 'Could not start IMU log: $e');
    }
  }

  void _watchControllerStatus(
    BleTransport transport,
    Iterable<String> deviceIds,
    ImuLogRecorder recorder,
  ) {
    for (final sub in _statusSubs) {
      unawaited(sub.cancel());
    }
    _statusSubs.clear();
    for (final id in deviceIds) {
      final client = ControllerControlClient(transport, id);
      unawaited(() async {
        try {
          if (!await client.isSupported()) return;
          if (!ref.mounted || _recorder != recorder) return;
          final initial = await client.readStatus();
          if (!ref.mounted || _recorder != recorder) return;
          recordControllerStatus(id, initial);
          final sub = client.statusStream().listen(
            (status) => recordControllerStatus(id, status),
            onError: (_) {},
          );
          if (!ref.mounted || _recorder != recorder) {
            await sub.cancel();
            return;
          }
          _statusSubs.add(sub);
        } catch (_) {
          // FF17 is optional (ESP32-only; absent on Pi WebSocket).
        }
      }());
    }
  }

  void _syncStats() {
    final recorder = _recorder;
    if (recorder == null || !ref.mounted) return;
    final sink = _sink;
    final sinkError = sink is ImuLogFileSink ? sink.error : null;
    state = state.copyWith(
      recordsWritten: recorder.recordsWritten,
      recordsDropped: recorder.recordsDropped,
      chunksRefused: recorder.chunksRefused,
      error: sinkError?.toString(),
    );
  }

  Future<void> stop() async {
    final recorder = _recorder;
    if (recorder == null) return;
    _recorder = null;
    final sink = _sink;
    _sink = null;

    _uiTimer?.cancel();
    _uiTimer = null;
    for (final sub in _statusSubs) {
      unawaited(sub.cancel());
    }
    _statusSubs.clear();

    if (ref.mounted) {
      ref.read(realDeviceProvider.notifier).setStreamValueTap(null);
      state = state.copyWith(busy: true);
    }

    final closeUs = _nowUs();
    await recorder.close(receivedAtUs: closeUs);
    final sinkError = sink is ImuLogFileSink ? sink.error : null;

    List<SavedImuLog> saved = state.saved;
    if (ref.mounted) {
      try {
        final store = await ref.read(imuLogStoreProvider.future);
        saved = store.list();
      } catch (_) {}
    }

    if (!ref.mounted) return;
    state = state.copyWith(
      recording: false,
      busy: false,
      recordsWritten: recorder.recordsWritten,
      recordsDropped: recorder.recordsDropped,
      chunksRefused: recorder.chunksRefused,
      error: sinkError?.toString(),
      saved: saved,
    );
  }
}
