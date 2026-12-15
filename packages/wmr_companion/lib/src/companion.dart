import 'dart:async';

import 'package:wmr_core/ble/ble_transport.dart';
import 'package:wmr_core/domain/axis_mapping.dart';
import 'package:wmr_core/domain/gamepad.dart';
import 'package:wmr_core/domain/hand_pipeline.dart';
import 'package:wmr_core/domain/imu_calibration.dart';
import 'package:wmr_core/domain/stick_centre.dart';
import 'package:wmr_core/protocol/controller_control.dart';
import 'package:wmr_core/protocol/firmware_version.dart';
import 'package:wmr_core/services/config_client.dart';
import 'package:wmr_core/services/controller_control_client.dart';
import 'package:wmr_core/services/controller_service.dart';
import 'package:wmr_core/services/echo_client.dart';
import 'package:wmr_tracking/wmr_tracking.dart';

import 'config.dart';
import 'errors.dart';
import 'models.dart';

/// The only required import for a host app.
///
/// Owns one bridge session: scan, connect, the requested stream mode, the
/// per-hand pipeline and the gamepad mapping. It exposes plain streams and
/// immutable models, with no Riverpod, widgets or static state, so a host can
/// adapt them to whatever state layer it already uses. Two instances in one
/// process are independent.
///
/// Lifecycle is explicit: [initialize] → [startScan]/[connect] →
/// [setStreamMode] → [dispose]. No work starts in the constructor. The
/// injected [BleTransport] stays owned by the caller: [dispose] closes the
/// active link, subscriptions, service and timers, but not the transport.
///
/// A `CompositeBleTransport` can be passed as [BleTransport]. It keeps this
/// session's subscriptions open while it moves the same bridge between the
/// Pi's TCP WebSocket and BLE GATT, so the streams and state above do not
/// restart on a fallback or an upgrade.
class WmrCompanion {
  WmrCompanion({
    required BleTransport ble,
    this._config = const WmrCompanionConfig(),
    this.onStickCentre,
  }) : _transport = ble;

  /// Called when a hand learns a new stick rest centre, so the host can save
  /// it. Restoring a saved centre through [setStickCentre] does not call it.
  final void Function(Hand hand, List<double> centre)? onStickCentre;

  final BleTransport _transport;
  WmrCompanionConfig _config;

  final StreamController<List<WmrBridgeDevice>> _bridges =
      StreamController.broadcast();
  final StreamController<WmrConnectionState> _connection =
      StreamController.broadcast();
  final StreamController<WmrControllerUpdate> _controllers =
      StreamController.broadcast();
  final StreamController<GamepadState> _gamepad = StreamController.broadcast();
  final StreamController<ControllerPose> _poses = StreamController.broadcast();
  final StreamController<WmrLinkSnapshot> _link = StreamController.broadcast();
  final StreamController<WmrException> _failures = StreamController.broadcast();
  late final StreamController<ControllerStatusV2> _controllerStatuses =
      StreamController.broadcast(
        onListen: _startControllerStatusSubscription,
        onCancel: _stopControllerStatusSubscription,
      );

  final Map<String, WmrBridgeDevice> _seen = {};
  final List<List<double>?> _stickCentres = [null, null];
  final List<({ImuCalibration? calibration, bool apply})> _calibrations = [
    (calibration: null, apply: false),
    (calibration: null, apply: false),
  ];
  final List<HandInput?> _latestInputs = [null, null];

  WmrConnectionState _state = WmrConnectionState.idle;
  String? _deviceId;
  WmrBridgeDevice? _bridge;
  ControllerService? _service;
  ControllerControlClient? _controllerControl;
  ConfigClient? _configClient;
  EchoClient? _echoClient;
  BridgeLinkSnapshot? _lastLink;
  DecodedStats? _lastStats;
  WmrProtocolVersion? _protocol;
  GamepadState? _previousGamepad;
  String? _reportedFault;

  StreamSubscription<BleScanResult>? _scanSub;
  StreamSubscription<BleConnectionState>? _connectionSub;
  StreamSubscription<ReceivedFrame>? _frameSub;
  StreamSubscription<DecodedSample>? _sampleSub;
  StreamSubscription<ModeState>? _modeSub;
  StreamSubscription<TrackingFrame>? _trackingSub;
  StreamSubscription<Map<String, WmrProtocolVersion>>? _protocolSub;
  // Cancelled in _stopControllerStatusSubscription() on disconnect and dispose.
  // ignore: cancel_subscriptions
  StreamSubscription<ControllerStatusV2>? _controllerStatusSub;
  Timer? _linkTimer;
  Timer? _reconnectTimer;
  int _reconnectAttempt = 0;
  TrackingSource? _trackingSource;
  SourceClockAligner? _trackingAligner;
  SixDofFuser? _fuser;

  bool _disposed = false;
  bool _intentionalDisconnect = false;
  bool _linkUp = false;
  bool _refreshingLink = false;

  /// The current lifecycle state.
  WmrConnectionState get state => _state;

  /// The connected bridge id, or null when not connected.
  String? get deviceId => _deviceId;

  /// The configuration in force. Setters return a new value here.
  WmrCompanionConfig get config => _config;

  /// The connected bridge's firmware version and FF feature matrix, read once
  /// after connect. Null before the first read completes, and when service
  /// discovery failed. Prefer [link], which republishes this on every snapshot.
  WmrProtocolVersion? get protocol => _protocol;

  /// FF17 controller status notifications (WMR_Bridge #70, firmware 0.1.1).
  ///
  /// The subscription is opened when the first listener attaches and is
  /// replaced after an automatic reconnect. A bridge without FF17 delivers no
  /// events; use [readControllerStatus] or [sendControllerCommand] to try it
  /// directly.
  Stream<ControllerStatusV2> get controllerStatus => _controllerStatuses.stream;

  /// Sends [command] over FF17, optionally addressed to [hand].
  ///
  /// Throws [StateError] when nothing is connected. A missing hand for a
  /// command that needs one, a firmware refusal and a write failure are all
  /// reported as a failed [ControllerCommandOutcome], not thrown.
  Future<ControllerCommandOutcome> sendControllerCommand(
    ControllerCommand command, {
    Hand? hand,
  }) {
    _ensureUsable();
    return _requireControllerControl().send(command, hand: hand?.wireIndex);
  }

  /// Reads the FF17 status once. See [controllerStatus] for notifications.
  ///
  /// Throws [StateError] when nothing is connected, [WmrTransportException]
  /// when the read fails and [FormatException] when the bridge returns a
  /// malformed value.
  Future<ControllerStatusV2> readControllerStatus() async {
    _ensureUsable();
    final client = _requireControllerControl();
    try {
      return await client.readStatus();
    } on FormatException {
      rethrow;
    } catch (error) {
      throw WmrTransportException('Could not read FF17 status', cause: error);
    }
  }

  /// Reads [hand]'s controller configuration block over FF13.
  ///
  /// Throws [StateError] when nothing is connected. A missing FF13, a block
  /// that never becomes ready, a bad CRC or a transport error is reported in
  /// the returned [ConfigReadResult].
  Future<ConfigReadResult> readConfig(Hand hand) {
    _ensureUsable();
    final client = _configClient;
    if (client == null) throw StateError('WmrCompanion is not connected');
    return client.read(hand.wireIndex);
  }

  /// Sends one FF15 echo ping and waits for its answer.
  ///
  /// [EchoClient.start] runs on the first call and the subscription is kept
  /// for later pings until the next connect or disconnect. Throws [StateError]
  /// when nothing is connected; a missing FF15 or a setup failure is reported
  /// as [EchoFailure.cancelled], a lost answer as [EchoFailure.timeout].
  Future<EchoResult> ping() async {
    _ensureUsable();
    final client = _echoClient;
    if (client == null) throw StateError('WmrCompanion is not connected');
    await client.start();
    return client.ping();
  }

  /// Scan results, strongest first, de-duplicated by id.
  Stream<List<WmrBridgeDevice>> get bridges => _bridges.stream;

  /// Lifecycle changes.
  Stream<WmrConnectionState> get connection => _connection.stream;

  /// One event per FF11 frame (raw mode) or FF12/FF14 sample (decoded modes).
  Stream<WmrControllerUpdate> get controllers => _controllers.stream;

  /// Mapped two-handed gamepad state, one event per decoded sample.
  Stream<GamepadState> get gamepad => _gamepad.stream;

  /// Fused 6DoF controller poses, one event per decoded sample, while a
  /// tracking source is attached through [attachTrackingSource]. Position is
  /// null until the source supplies a head or hand anchor.
  Stream<ControllerPose> get poses => _poses.stream;

  /// Link parameters and counters, on connect, on mode change and once a
  /// second while connected.
  Stream<WmrLinkSnapshot> get link => _link.stream;

  /// Typed, non-fatal errors: scan failures and stream-mode faults that did
  /// not come from an awaited call. Fatal calls also throw.
  Stream<WmrException> get failures => _failures.stream;

  /// Transitional access to the underlying controller service for the
  /// reference app's diagnostic screens during the phase 2–4 migration.
  ///
  /// Not part of the stable facade: new consumers should use [controllers],
  /// [gamepad] and [link]. It goes away once the app's screens move onto the
  /// facade.
  ControllerService? get debugControllerService => _service;

  /// Resets the session to idle.
  ///
  /// Adapter state and permission checks live in the BLE package (phase 3),
  /// so this phase only validates that the facade is usable. Kept in the
  /// lifecycle so call sites do not change later.
  Future<void> initialize() async {
    _ensureUsable();
    if (_service == null && _state != WmrConnectionState.scanning) {
      _setState(WmrConnectionState.idle);
    }
  }

  /// Starts a scan and publishes [bridges] until [stopScan] or a connect.
  Future<void> startScan() async {
    _ensureUsable();
    await _scanSub?.cancel();
    _seen.clear();
    _bridges.add(const []);
    _setState(WmrConnectionState.scanning);
    _scanSub = _transport.scan().listen(
      (result) {
        final device = WmrBridgeDevice(
          id: result.deviceId,
          name: result.name,
          rssi: result.rssi,
        );
        _seen[device.id] = device;
        final devices = _seen.values.toList()
          ..sort((a, b) => (b.rssi ?? -1000).compareTo(a.rssi ?? -1000));
        if (!_bridges.isClosed) _bridges.add(devices);
      },
      onError: (Object error) {
        final exception = WmrTransportException('Scan failed', cause: error);
        _failures.add(exception);
        if (!_disposed) _setState(WmrConnectionState.failed);
      },
      onDone: () {
        _scanSub = null;
        if (!_disposed && _state == WmrConnectionState.scanning) {
          _setState(
            _service == null
                ? WmrConnectionState.idle
                : WmrConnectionState.ready,
          );
        }
      },
    );
  }

  /// Stops the scan, keeping any connection.
  Future<void> stopScan() async {
    await _scanSub?.cancel();
    _scanSub = null;
    await _transport.stopScan();
    if (!_disposed && _state == WmrConnectionState.scanning) {
      _setState(
        _service == null ? WmrConnectionState.idle : WmrConnectionState.ready,
      );
    }
  }

  /// Connects to [bridge] and enables [WmrCompanionConfig.streamMode].
  ///
  /// Throws [WmrConnectionException] when the link cannot be established and
  /// [WmrStreamModeException] when the link is up but the stream did not
  /// enable. In the latter case [state] is [WmrConnectionState.ready] and the
  /// fault is on [link]; the caller can retry [setStreamMode].
  Future<void> connect(WmrBridgeDevice bridge) async {
    _ensureUsable();
    await stopScan();
    await _disposeSession();

    _deviceId = bridge.id;
    _bridge = bridge;
    _setState(WmrConnectionState.connecting);

    final service = _service = _createService(bridge.id);
    _subscribeToService(service);
    _watchConnection(bridge.id);

    try {
      await service.start();
    } catch (error) {
      if (!identical(_service, service)) return;
      await _disposeSession();
      final exception = WmrConnectionException(
        'Could not connect to ${bridge.name ?? bridge.id}',
        deviceId: bridge.id,
        cause: error,
      );
      _failures.add(exception);
      _setState(WmrConnectionState.failed);
      throw exception;
    }
    if (_disposed || !identical(_service, service)) return;

    _linkUp = true;
    _reconnectAttempt = 0;
    _setState(WmrConnectionState.ready);
    _controllerControl = ControllerControlClient(_transport, bridge.id);
    _configClient = ConfigClient(_transport, bridge.id);
    _echoClient = EchoClient(_transport, bridge.id);
    _restartControllerStatusSubscription();
    _startLinkPolling();
    final fault = service.fault;
    if (fault != null) {
      throw _reportFault(fault);
    }
  }

  /// Switches the active stream without reconnecting.
  ///
  /// Throws [WmrStreamModeException] when the bridge refuses (for example
  /// ATT 0x80 because another stream is still enabled) or the MTU is too
  /// small for the requested stream.
  Future<void> setStreamMode(StreamMode mode) async {
    _ensureUsable();
    _config = _config.copyWith(streamMode: mode);
    final service = _service;
    if (service == null) {
      _emitLink();
      return;
    }
    try {
      await service.setMode(mode);
    } on WmrException {
      rethrow;
    } catch (error) {
      throw WmrTransportException('Could not switch stream', cause: error);
    }
    // A reconnect during the await replaced the service; the new one already
    // started from the updated config, so its fault belongs to that session.
    if (!identical(service, _service)) return;
    final fault = service.fault;
    if (fault != null) throw _reportFault(fault);
  }

  /// Closes the link and returns to [WmrConnectionState.idle].
  Future<void> disconnect() async {
    _intentionalDisconnect = true;
    try {
      await stopScan();
      final id = _deviceId;
      await _disposeSession();
      if (id != null) {
        try {
          await _transport.disconnect(id);
        } catch (error) {
          _failures.add(
            WmrTransportException('Could not disconnect', cause: error),
          );
        }
      }
      _deviceId = null;
      _bridge = null;
      if (!_disposed) _setState(WmrConnectionState.idle);
    } finally {
      _intentionalDisconnect = false;
    }
  }

  /// Replaces the gamepad thresholds and choices. Takes effect on the next
  /// sample.
  void setGamepadConfig(GamepadConfig config) {
    _config = _config.copyWith(gamepad: config);
  }

  /// Applies [mapping] to both hands from the next sample on.
  void setAxisMapping(AxisMapping mapping) {
    _config = _config.copyWith(axisMapping: mapping);
    _service?.setMapping(mapping);
  }

  /// Applies [fusion] to both hands from the next sample on.
  void setFusion(FusionConfig fusion) {
    _config = _config.copyWith(fusion: fusion);
    _service
      ?..setFilterKind(fusion.kind)
      ..setFilterTuning(fusion.tuning);
  }

  /// Applies [sticks] to both hands from the next sample on.
  void setStickConfig(StickConfig sticks) {
    _config = _config.copyWith(sticks: sticks);
    _service?.setStickConfig(sticks);
  }

  /// Restores a saved rest centre for [hand], before or after connecting.
  void setStickCentre(Hand hand, double x, double y) {
    _stickCentres[hand.wireIndex] = [x, y];
    _service?.setStickCentre(hand.wireIndex, x, y);
  }

  /// Forgets the saved rest centre of [hand].
  void clearStickCentre(Hand hand) {
    _stickCentres[hand.wireIndex] = null;
    _service?.clearStickCentre(hand.wireIndex);
  }

  /// Applies an FF13 calibration to [hand]'s samples when [apply] is true.
  /// Stored until the next connect and re-applied to the new session.
  void setFf13Calibration(
    Hand hand,
    ImuCalibration? calibration, {
    required bool apply,
  }) {
    _calibrations[hand.wireIndex] = (calibration: calibration, apply: apply);
    _service?.setFf13Calibration(
      hand.wireIndex,
      calibration,
      apply: apply && calibration != null,
    );
  }

  /// Takes the current stick position of [hand] as its rest centre.
  void recentreStick(Hand hand) => _service?.recentreStick(hand.wireIndex);

  /// Re-estimates the gyro bias of [hand] from the next stationary second.
  void recalibrate(Hand hand) => _service?.recalibrate(hand.wireIndex);

  /// Resets the view-frame yaw of [hand] without touching pitch and roll.
  void resetYaw(Hand hand) => _service?.resetYaw(hand.wireIndex);

  /// Attaches a head/hand tracking source used to lift controller orientation
  /// to 6DoF.
  ///
  /// The facade owns the source after this call: it starts it, re-stamps its
  /// frames onto the BLE transport's monotonic clock and feeds them to a
  /// [SixDofFuser]. Each decoded controller sample then emits a
  /// [ControllerPose] on [poses]. Attaching a second source detaches and
  /// disposes the first.
  ///
  /// Tracking is independent of the bridge connection: attach before
  /// [connect] to have poses ready for the first sample. Only the controller
  /// IMU is required; without a head or hand anchor [ControllerPose.position]
  /// stays null and [ControllerPose.source] is
  /// [ControllerPoseSource.orientationOnly].
  Future<void> attachTrackingSource(TrackingSource source) async {
    _ensureUsable();
    await detachTrackingSource();
    if (_disposed) {
      // dispose() ran while detachTrackingSource() was awaiting. The facade
      // owns the source now, so release it rather than starting a leaked one.
      try {
        await source.stop();
      } catch (_) {
        // Teardown is best-effort; the source was never started.
      }
      try {
        await source.dispose();
      } catch (_) {
        // See above.
      }
      _ensureUsable();
    }
    _trackingSource = source;
    _trackingAligner = SourceClockAligner();
    _fuser = SixDofFuser();
    _trackingSub = source.frames.listen(
      (frame) {
        final aligner = _trackingAligner;
        final fuser = _fuser;
        if (aligner == null || fuser == null) return;
        final arrivalNs = _transport.clock.nowUs * 1000;
        final hostNs = aligner.align(
          sourceTimeNs: frame.timeNs,
          hostTimeNs: arrivalNs,
        );
        fuser.onTrackingFrame(frame.withHostTime(hostNs));
      },
      onError: (Object error, StackTrace stackTrace) {
        if (!_failures.isClosed) {
          _failures.add(
            WmrTrackingException('Tracking source failed', cause: error),
          );
        }
      },
    );
    try {
      await source.start();
    } catch (error) {
      await detachTrackingSource();
      throw WmrTrackingException(
        'Tracking source could not start',
        cause: error,
      );
    }
  }

  /// Stops and disposes the attached tracking source, if any, and clears the
  /// fuser. Safe to call when no source is attached.
  Future<void> detachTrackingSource() async {
    await _trackingSub?.cancel();
    _trackingSub = null;
    final source = _trackingSource;
    _trackingSource = null;
    _trackingAligner = null;
    _fuser = null;
    if (source == null) return;
    try {
      await source.stop();
    } catch (_) {
      // Teardown is best-effort; the link/session teardown wins.
    }
    try {
      await source.dispose();
    } catch (_) {
      // See above.
    }
  }

  /// Releases the session, subscriptions and timers and closes the BLE link.
  /// The transport itself is left alone: whoever created it disposes it.
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await _scanSub?.cancel();
    _scanSub = null;
    await detachTrackingSource();
    final deviceId = _deviceId;
    await _disposeSession();
    _deviceId = null;
    _bridge = null;
    _state = WmrConnectionState.idle;
    if (deviceId != null) {
      try {
        await _transport.disconnect(deviceId);
      } catch (_) {
        // Disposal is best-effort: a link that already dropped needs no
        // further error surfaced to a caller that is tearing down.
      }
    }
    await _bridges.close();
    await _connection.close();
    await _controllers.close();
    await _gamepad.close();
    await _poses.close();
    await _link.close();
    await _controllerStatuses.close();
    await _failures.close();
  }

  ControllerService _createService(String deviceId) {
    final service = ControllerService(
      _transport,
      deviceId,
      mode: _config.streamMode,
      mapping: _config.axisMapping,
      filterKind: _config.fusion.kind,
      filterTuning: _config.fusion.tuning,
      stickConfig: _config.sticks,
      // Record every learned or recentred value before forwarding it to the
      // host. A facade reconnect builds a new service from _stickCentres, so
      // a host that only persists the callback value would otherwise get the
      // old centre back.
      onStickCentre: (hand, centre) {
        final h = Hand.of(hand);
        _stickCentres[h.wireIndex] = List<double>.unmodifiable(centre);
        onStickCentre?.call(h, List.unmodifiable(centre));
      },
    );
    for (var h = 0; h < _stickCentres.length; h++) {
      final centre = _stickCentres[h];
      if (centre == null) {
        service.clearStickCentre(h);
      } else {
        service.setStickCentre(h, centre[0], centre[1]);
      }
      final calibration = _calibrations[h];
      service.setFf13Calibration(
        h,
        calibration.calibration,
        apply: calibration.apply && calibration.calibration != null,
      );
    }
    return service;
  }

  void _subscribeToService(ControllerService service) {
    _frameSub = service.frames.listen((frame) => _onFrame(service, frame));
    _sampleSub = service.decodedSamples.listen(
      (sample) => _onSample(service, sample),
    );
    _modeSub = service.modeChanges.listen(_onModeChange);
    _protocolSub = service.protocolChanges.listen((protocols) {
      if (!identical(service, _service)) return;
      final protocol = protocols[_deviceId];
      if (protocol == _protocol) return;
      _protocol = protocol;
      _emitLink();
    });
  }

  void _onFrame(ControllerService service, ReceivedFrame frame) {
    if (!identical(service, _service)) return;
    final hand = Hand.of(frame.frame.hand);
    final raw = service.stats.hands[frame.frame.hand];
    if (_controllers.isClosed) return;
    _controllers.add(
      WmrControllerUpdate(
        hand: hand,
        receivedAtUs: frame.receivedAtUs,
        bridgeId: frame.bridgeId,
        frame: frame.frame,
        stats: WmrHandStats(
          frames: raw.frames,
          incompleteFrames: raw.incomplete,
          lastSequence: raw.lastSequence,
          sequenceGaps: raw.gaps,
          outOfOrder: raw.outOfOrder,
        ),
      ),
    );
  }

  void _onSample(ControllerService service, DecodedSample sample) {
    if (!identical(service, _service)) return;
    final hand = Hand.of(sample.record.hand);
    final orientation = sample.orientation;
    final fuser = _fuser;
    if (fuser != null && !_poses.isClosed) {
      _poses.add(
        fuser.update(
          hand: hand == Hand.left ? TrackedHand.left : TrackedHand.right,
          orientation: orientation,
          hostTimeNs: sample.receivedAtUs * 1000,
        ),
      );
    }
    final input = HandInput.fromSample(sample);
    _latestInputs[hand.wireIndex] = input;
    final decoded = service.decodedStats.hands[sample.record.hand];
    if (!_controllers.isClosed) {
      _controllers.add(
        WmrControllerUpdate(
          hand: hand,
          receivedAtUs: sample.receivedAtUs,
          bridgeId: sample.bridgeId,
          decoded: sample.record,
          orientation: sample.orientation,
          input: input,
          stats: WmrHandStats(
            records: decoded.records,
            rateHz: decoded.rateHz,
            lastSequence: decoded.lastSequence,
            sequenceGaps: decoded.sequenceGaps,
            outOfOrder: decoded.outOfOrder,
            missingFromTicks: decoded.missingFromTicks,
            periodTicks: decoded.periodTicks,
            dt: decoded.dt,
            windowLoss: decoded.windowLoss,
          ),
        ),
      );
    }
    final gamepad = mapGamepad(
      _latestInputs[0],
      _latestInputs[1],
      _config.gamepad,
      previous: _previousGamepad,
    );
    _previousGamepad = gamepad;
    if (!_gamepad.isClosed) _gamepad.add(gamepad);
  }

  void _onModeChange(ModeState mode) {
    final fault = mode.fault;
    if (fault == null) {
      _reportedFault = null;
    } else {
      final key = '${fault.kind}|${fault.message}';
      if (key != _reportedFault) {
        _reportedFault = key;
        _failures.add(_streamModeException(fault));
      }
    }
    _emitLink();
  }

  void _watchConnection(String deviceId) {
    _linkUp = false;
    _connectionSub = _transport.connectionState(deviceId).listen((state) {
      if (state == BleConnectionState.connected) {
        _linkUp = true;
        return;
      }
      if (state == BleConnectionState.disconnected &&
          _linkUp &&
          !_intentionalDisconnect &&
          !_disposed) {
        _linkUp = false;
        _onUnexpectedDisconnect();
      }
    });
  }

  void _onUnexpectedDisconnect() {
    _linkTimer?.cancel();
    _linkTimer = null;
    _lastStats = null;
    _lastLink = null;
    _protocol = null;
    _controllerControl = null;
    _configClient = null;
    final echo = _echoClient;
    _echoClient = null;
    if (echo != null) unawaited(echo.dispose());
    _stopControllerStatusSubscription();
    if (!_config.autoReconnect) {
      _setState(WmrConnectionState.failed);
      return;
    }
    _reconnectAttempt = 0;
    _scheduleReconnect();
  }

  void _scheduleReconnect() {
    if (_disposed) return;
    final delays = _config.reconnectBackoff;
    if (_reconnectAttempt >= delays.length) {
      _setState(WmrConnectionState.failed);
      return;
    }
    final delay = delays[_reconnectAttempt++];
    _setState(WmrConnectionState.reconnecting);
    _reconnectTimer?.cancel();
    _reconnectTimer = Timer(delay, () {
      _reconnectTimer = null;
      unawaited(_attemptReconnect());
    });
  }

  Future<void> _attemptReconnect() async {
    final bridge = _bridge;
    if (_disposed || bridge == null) return;
    try {
      await connect(bridge);
    } catch (_) {
      // connect already published the typed failure and state. A stream fault
      // leaves the link ready, so it is not a reason to dial again.
      if (!_disposed && _state != WmrConnectionState.ready) {
        _scheduleReconnect();
      }
    }
  }

  ControllerControlClient _requireControllerControl() {
    final client = _controllerControl;
    if (client == null) throw StateError('WmrCompanion is not connected');
    return client;
  }

  void _startControllerStatusSubscription() {
    final client = _controllerControl;
    if (client == null || _controllerStatusSub != null) return;
    try {
      _controllerStatusSub = client.statusStream().listen(
        (status) {
          if (!_controllerStatuses.isClosed) _controllerStatuses.add(status);
        },
        onError: (Object error) {
          if (!_failures.isClosed) {
            _failures.add(
              WmrTransportException(
                'FF17 status subscription failed',
                cause: error,
              ),
            );
          }
        },
      );
    } catch (error) {
      if (!_failures.isClosed) {
        _failures.add(
          WmrTransportException(
            'FF17 status subscription failed',
            cause: error,
          ),
        );
      }
    }
  }

  void _stopControllerStatusSubscription() {
    final sub = _controllerStatusSub;
    _controllerStatusSub = null;
    unawaited(sub?.cancel());
  }

  void _restartControllerStatusSubscription() {
    _stopControllerStatusSubscription();
    if (_controllerStatuses.hasListener) {
      _startControllerStatusSubscription();
    }
  }

  void _startLinkPolling() {
    _linkTimer?.cancel();
    _linkTimer = Timer.periodic(
      const Duration(seconds: 1),
      (_) => unawaited(_refreshLink()),
    );
    unawaited(_refreshLink());
  }

  Future<void> _refreshLink() async {
    final service = _service;
    final deviceId = _deviceId;
    if (_refreshingLink || service == null || deviceId == null || _disposed) {
      return;
    }
    _refreshingLink = true;
    try {
      if (_state == WmrConnectionState.ready) {
        final link = await service.bridgeLink(deviceId);
        // A disconnect or replacement session may land during the platform
        // read. It must not restore the old bridge's silence or link fields.
        if (_disposed ||
            _service != service ||
            _deviceId != deviceId ||
            _state != WmrConnectionState.ready) {
          return;
        }
        _lastLink = link;
        _lastStats = service.decodedStats;
      }
    } finally {
      _refreshingLink = false;
    }
    _emitLink();
  }

  void _emitLink() {
    if (_link.isClosed) return;
    final service = _service;
    _link.add(
      WmrLinkSnapshot(
        state: _state,
        deviceId: _deviceId,
        mtu: _lastLink?.mtu,
        rssi: _lastLink?.rssi,
        connectionIntervalUs: _lastLink?.connectionIntervalUs,
        phy: _lastLink?.phy,
        mode: service?.mode ?? _config.streamMode,
        fault: service == null ? null : _faultOf(service.fault),
        stats: _lastStats,
        protocol: _protocol,
        stalled:
            _state == WmrConnectionState.ready && (_lastLink?.stalled ?? false),
        silentFor: _state == WmrConnectionState.ready
            ? _lastLink?.silentFor
            : null,
      ),
    );
  }

  WmrStreamModeException _reportFault(ModeFault fault) {
    final exception = _streamModeException(fault);
    _reportedFault = '${fault.kind}|${fault.message}';
    _failures.add(exception);
    _emitLink();
    return exception;
  }

  WmrStreamModeException _streamModeException(ModeFault fault) =>
      WmrStreamModeException(fault.message, switch (fault.kind) {
        ModeFaultKind.otherStreamActive =>
          WmrStreamModeFaultKind.otherStreamActive,
        ModeFaultKind.enableFailed => WmrStreamModeFaultKind.enableFailed,
        ModeFaultKind.disableFailed => WmrStreamModeFaultKind.disableFailed,
        ModeFaultKind.mtuTooSmall => WmrStreamModeFaultKind.mtuTooSmall,
      });

  WmrStreamModeFault? _faultOf(ModeFault? fault) => fault == null
      ? null
      : WmrStreamModeFault(switch (fault.kind) {
          ModeFaultKind.otherStreamActive =>
            WmrStreamModeFaultKind.otherStreamActive,
          ModeFaultKind.enableFailed => WmrStreamModeFaultKind.enableFailed,
          ModeFaultKind.disableFailed => WmrStreamModeFaultKind.disableFailed,
          ModeFaultKind.mtuTooSmall => WmrStreamModeFaultKind.mtuTooSmall,
        }, fault.message);

  void _setState(WmrConnectionState next) {
    _state = next;
    if (!_connection.isClosed) _connection.add(next);
    _emitLink();
  }

  Future<void> _disposeSession() async {
    _linkTimer?.cancel();
    _linkTimer = null;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _stopControllerStatusSubscription();
    final echo = _echoClient;
    _echoClient = null;
    _configClient = null;
    _controllerControl = null;
    await _connectionSub?.cancel();
    _connectionSub = null;
    await _frameSub?.cancel();
    _frameSub = null;
    await _sampleSub?.cancel();
    _sampleSub = null;
    await _modeSub?.cancel();
    _modeSub = null;
    await _protocolSub?.cancel();
    _protocolSub = null;
    final service = _service;
    _service = null;
    _latestInputs[0] = null;
    _latestInputs[1] = null;
    _previousGamepad = null;
    _lastLink = null;
    _lastStats = null;
    _protocol = null;
    _linkUp = false;
    if (service != null) await service.dispose();
    if (echo != null) await echo.dispose();
  }

  void _ensureUsable() {
    if (_disposed) throw StateError('WmrCompanion has been disposed');
  }
}
