import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:wmr_core/ble/ble_transport.dart';
import 'package:wmr_core/protocol/gatt.dart';
import 'package:wmr_ws/wmr_ws.dart';

import 'link_timeline.dart';

/// Which leg of a [CompositeBleTransport] currently carries a bridge.
enum CompositeLeg { tcp, ble }

/// Typed description of a Wi-Fi endpoint that refused to prove its identity
/// because it did not offer challenge-response authentication over a
/// non-loopback plaintext link.
class UnverifiedBridgeRefusal {
  const UnverifiedBridgeRefusal({
    required this.host,
    required this.port,
    this.bridgeId,
  });

  final String host;
  final int port;
  final String? bridgeId;
}

/// Snapshot of a route's BLE fallback candidate readiness.
class BleFallbackReadiness {
  const BleFallbackReadiness({
    required this.verifiedCount,
    required this.unverifiedCount,
    this.bridgeId,
    this.activeLeg,
  });

  final int verifiedCount;
  final int unverifiedCount;
  final String? bridgeId;
  final CompositeLeg? activeLeg;

  int get totalCount => verifiedCount + unverifiedCount;
  bool get hasVerified => verifiedCount > 0;
  bool get hasCandidate => totalCount > 0;
}

/// A [BleTransport] that prefers the Pi's WebSocket (TCP) link and falls back
/// to BLE GATT, keeping one logical connection across the switch.
///
/// The primary transport is a [WmrWsTransport] (the Linux/Raspberry Pi daemon
/// on `ws://<host>:8765/wmr`). The fallback is any [BleTransport], normally
/// `UniversalBleTransport` from `wmr_ble`. A bridge is dialled over TCP when
/// an endpoint is known, either because the caller configured/discovered one
/// or because the FF16 endpoint document was read over BLE. When TCP cannot
/// connect, or drops later, the same bridge is dialled over BLE GATT. While
/// the bridge is on BLE, [upgradeInterval] retries TCP; when it succeeds the
/// notification subscriptions move to TCP without being closed. For
/// [upgradeRetryWindow] after a failover a failed retry redials within
/// [upgradeRetryDelay] instead of waiting a whole tick, so a bridge whose
/// LAN link is coming back is reached in seconds rather than tick-quantised
/// attempts. One upgrade dial runs at most [upgradeProbeBudget] — less
/// when [tcpProbeBudget] is shorter — so a failed pass ends fast and the
/// cadence, not a hanging dial, paces the retries. TCP is probed only
/// while a LAN interface is up, and never for
/// longer than [tcpProbeBudget], so a phone with Wi-Fi off reaches BLE
/// immediately.
///
/// Bridges are identified by the daemon's stable `bridge_id` once a hello or
/// an FF16 endpoint document has supplied it. Two scan results that resolve
/// to the same id are published once by [scan]. Before an id has been learned,
/// a BLE result and a TCP result cannot be matched, so both are published.
///
/// ## BLE radio use
///
/// Following the per-client CCCD rule, the composite turns its own BLE
/// notifications off when TCP becomes active. It writes 0x0000 only to the
/// characteristics it had enabled; it never asks the bridge to silence other
/// clients. FF15 (echo) is the exception: it stays on until the answers to
/// pings already written on BLE have landed, then goes off too.
///
/// ## Stall detection
///
/// A TCP socket whose peer vanished stays open and silent. [WmrWsTransport]
/// probes it with a liveness `ping`, closes the session when no `pong` arrives
/// and reports `disconnected`; this composite then closes the stalled leg,
/// dials BLE and re-subscribes the live channels' CCCDs, keeping the
/// connection state `connected` across the switch. A loss reported while a
/// switch still holds the route is remembered and retried when that switch
/// finishes, so a dial that goes silent during activation cannot leave the
/// route marked connected on a dead leg. Every step of that recovery, and of
/// an upgrade dial back to TCP, is stamped on the route's timeline;
/// [linkTimelineFor] exposes the marks so a host can show how long the stall
/// took to detect and the switch to land. The top-level marks and the
/// episode's dial-attempt count carry the most recent episode;
/// [linkTimelineFor] also carries an ordered history of the last finished
/// episodes with the same marks and count, so a stall that a later switch
/// superseded stays readable.
///
/// ## Clock
///
/// [clock] is the TCP transport's clock. BLE notifications are re-stamped
/// onto it as the composite receives them, so a failover does not move the
/// timeline seen by `ControllerService`.
class CompositeBleTransport implements BleTransport {
  CompositeBleTransport({
    required this.tcp,
    required this.ble,
    this.upgradeInterval = const Duration(seconds: 2),
    this.upgradeRetryDelay = const Duration(milliseconds: 100),
    this.upgradeRetryWindow = const Duration(seconds: 30),
    this.upgradeProbeBudget = const Duration(milliseconds: 300),
    this.bleScanWait = const Duration(seconds: 5),
    this.tcpProbeBudget = const Duration(seconds: 3),
    this.tcpCandidateShareCap = const Duration(milliseconds: 250),
    this.echoDrainTimeout = const Duration(milliseconds: 1200),
    this.bleUnsubscribeTimeout = const Duration(milliseconds: 250),
    this.prewarmBleStandby = false,
    this.lanAvailable,
    this.disposeBle = true,
    this.onTokenLearned,
    this.onTokenInvalidated,
    this.onTokenMismatch,
    this.onUnverifiedBridge,
    this.onNotifyUnsupported,
    this.authRetryBackoff = const Duration(seconds: 4),
    this.authRetryBackoffMax = const Duration(seconds: 60),
    this.authMaxAttempts = 5,
  }) : clock = tcp.clock;

  /// Primary WebSocket transport.
  final WmrWsTransport tcp;

  /// Fallback GATT transport.
  ///
  /// The parameter is a [BleTransport] rather than a concrete
  /// `UniversalBleTransport` so this package stays pure Dart; a Flutter host
  /// passes `UniversalBleTransport` from `wmr_ble`.
  final BleTransport ble;

  @override
  final MonotonicClock clock;

  /// How often a bridge on BLE is probed for a working TCP endpoint. A
  /// non-positive duration disables the automatic upgrade.
  final Duration upgradeInterval;

  /// How soon a failed upgrade dial is retried while the post-failover
  /// window ([upgradeRetryWindow]) is still open.
  ///
  /// A failover means the LAN link went down and is coming back — a port
  /// that refused one moment can answer the next — so a failed probe
  /// redials at this cadence instead of waiting a whole [upgradeInterval]
  /// tick: the bench's 9–10 s upgrade gap was mostly tick-quantised
  /// retries of a port that had been up for seconds. With the 100 ms
  /// default, a port that comes back while a dial is in flight is reached
  /// at most [upgradeProbeBudget] plus this delay later, and no Pi
  /// reachability check stands between the failed dial and the next one.
  /// A non-positive duration disables the fast re-arm; the periodic tick
  /// then paces the retries alone.
  final Duration upgradeRetryDelay;

  /// How long after a failover a failed upgrade dial keeps the fast
  /// [upgradeRetryDelay] cadence.
  ///
  /// The window opens when the failover lands on BLE and closes this long
  /// later; past it, a failed dial waits for the periodic [upgradeInterval]
  /// tick, so the fast cadence cannot keep churning the radio interface
  /// while a Wi-Fi link stays down. A non-positive duration disables the
  /// fast cadence entirely.
  final Duration upgradeRetryWindow;

  /// The longest one upgrade dial from BLE may run before the pass is
  /// abandoned.
  ///
  /// BLE carries the route's traffic while the dial runs, so a port that
  /// has not answered inside this bound is torn down at once and the
  /// failed pass ends here — inside the post-failover window the re-arm
  /// redials at the fast [upgradeRetryDelay] cadence, and outside it the
  /// periodic [upgradeInterval] tick paces the next attempt — instead of
  /// the leg's radio being held for a whole [tcpProbeBudget]. A
  /// [tcpProbeBudget] shorter than this still wins, and a non-positive
  /// duration disables the upgrade dial, so a route on BLE stays there.
  final Duration upgradeProbeBudget;

  /// How long [connect] waits for a BLE scan hit when every TCP candidate
  /// failed while a [scan] is still running. Zero disables the wait.
  ///
  /// Without this, a TCP refusal that returns faster than the radio scan can
  /// leave the BLE leg with no candidate, so the failover never happens.
  final Duration bleScanWait;

  /// Total time allowed for dialling the TCP candidates of one bridge.
  ///
  /// The BLE leg is always available here, so a Wi-Fi dial that hangs must not
  /// hold the session: after the budget the composite gives up on TCP and
  /// dials BLE instead. Each candidate gets an equal share of what is left,
  /// cut to [tcpCandidateShareCap] where the share is longer, so a dead
  /// address can neither consume the whole budget nor hold a full share
  /// before a live one is tried, and an attempt that outlives its share is
  /// torn down at once, so the next probe dials fresh instead of joining the
  /// abandoned session. The last candidate alone is never cut: no live
  /// candidate hides behind it, so it keeps the whole remaining budget and a
  /// handshake slower than the cap still lands. A non-positive duration
  /// disables the TCP probe entirely.
  final Duration tcpProbeBudget;

  /// The longest share of [tcpProbeBudget] a dialling candidate may hold
  /// while another still waits behind it.
  ///
  /// A candidate whose port never answers — the remembered address of a link
  /// that just stalled — then holds the attempt for at most this long, its
  /// abandoned session is torn down at once and the next candidate is
  /// dialled, so a candidate that can answer is reached within this bound of
  /// the attempt's start instead of after a full equal slice of the budget.
  /// The last candidate is exempt: no live candidate hides behind it, so it
  /// keeps the whole remaining budget and a handshake slower than this cap
  /// still lands. A non-positive duration leaves every candidate with its
  /// uncapped equal slice.
  final Duration tcpCandidateShareCap;

  /// How long a BLE FF15 echo subscription is kept open after the route moves
  /// to TCP, waiting for the answers to pings already written on BLE.
  ///
  /// The bridge answers FF15 only while its CCCD is on, so cancelling the
  /// subscription during the upgrade drops the last ping and the app reports a
  /// timeout. Once the answers land (or this window closes) the subscription
  /// is cancelled and the CCCD turned off. A non-positive duration cancels it
  /// at once.
  final Duration echoDrainTimeout;

  /// Longest time [_disableBleNotifications] waits for pending `ble.unsubscribe`
  /// GATT writes before returning, so a wedged BLE adapter cannot hang
  /// [disconnect], [suspendBleStreams], or [dispose].
  final Duration bleUnsubscribeTimeout;

  /// Whether to pre-connect a standby BLE GATT link (`connect` -> `requestMtu`
  /// -> `discoverServices` -> `FF16` verify, with stream CCCDs OFF) while TCP
  /// is active, so a TCP->BLE failover activates `FF14` immediately.
  ///
  /// Opt-in (default `false`) so existing callers/tests keep their initial
  /// `disconnected` BLE expectation.
  final bool prewarmBleStandby;

  /// Whether a LAN interface is currently up, checked before any TCP probe.
  ///
  /// A host supplies this (the companion app checks its network interfaces).
  /// With Wi-Fi off, dialling the Pi's remembered LAN address can only time
  /// out, and doing so before the BLE fallback is what made a Bluetooth
  /// connect look like a 30 s stall. Null means unknown, and TCP is attempted.
  final Future<bool> Function()? lanAvailable;

  /// Whether [dispose] also disposes [ble]. A host that shares one BLE
  /// transport between several composites (the Bluetooth tab and an opt-in
  /// Wi-Fi fallback) sets this to false and owns the transport itself.
  final bool disposeBle;

  /// Called when the FF13 encrypted read supplies the bridge token, with the
  /// stable `bridge_id`, the LAN hosts and the port the FF16 document
  /// reported.
  ///
  /// The composite keeps the token only for the current dial. A host that
  /// wants it after an app restart, so Wi-Fi can authenticate while Bluetooth
  /// is off, saves it here together with the endpoint (hosts and port). The
  /// callback must not log the token; an exception it throws is swallowed so
  /// the dial still proceeds.
  final void Function(
    String bridgeId,
    List<String> hosts,
    int port,
    String token,
  )?
  onTokenLearned;

  /// Called with the `bridge_id` when a Wi-Fi dial was refused with
  /// `auth_failed` / close 4401, so the host drops the token it cached for
  /// that bridge. Exceptions are swallowed.
  final void Function(String bridgeId, List<String> hosts)? onTokenInvalidated;

  /// Called once with the `bridge_id` when [authMaxAttempts] Wi-Fi dials in a
  /// row were refused and BLE FF13 supplied no newer token: the host should
  /// prompt the user (token mismatch). Wi-Fi upgrade stops until a new BLE
  /// session or a landed dial resets it. Exceptions are swallowed.
  final void Function(String bridgeId)? onTokenMismatch;

  /// Called during an explicit [connect] dial when TCP fails with
  /// [WmrWsAuthFailure.unverifiedBridge], even when BLE fallback then carries
  /// the session. Never called from background upgrade probes or failover
  /// recovery. Exceptions are swallowed.
  final void Function(UnverifiedBridgeRefusal refusal)? onUnverifiedBridge;

  /// Called when the bridge refuses notifications on a characteristic
  /// (`org.bluez.Error.NotSupported`, a Pi in provisioning-only BLE mode).
  /// The subscription is not retried and no stream error is raised.
  final void Function(String deviceId, String characteristicUuid)?
  onNotifyUnsupported;

  /// First wait after an auth-refused Wi-Fi dial; it doubles per refusal up
  /// to [authRetryBackoffMax].
  final Duration authRetryBackoff;
  final Duration authRetryBackoffMax;

  /// Consecutive auth refusals after which Wi-Fi upgrade stops.
  final int authMaxAttempts;

  final Map<String, _Route> _routes = {};
  final StreamController<String> _tcpReceipts = StreamController.broadcast();

  /// Emits a route's device ID as soon as `first_tcp_record_us` is stamped on
  /// its link timeline after an upgrade or recovery dial.
  Stream<String> get tcpReceipts => _tcpReceipts.stream;

  /// The timeline of each route that was torn down, so an attempt still in
  /// flight at teardown can record its outcome and a host can read it. A new
  /// route for the device replaces it.
  final Map<String, LinkTimelineRecorder> _closedTimelines = {};
  final Map<String, String> _bridgeIds = {};
  final Map<String, String> _ff16VerifiedBridgeIds = {};
  final Map<String, _ScanHit> _scanHits = {};
  final StreamController<String> _readinessChanges =
      StreamController.broadcast();
  bool _disposed = false;
  bool _scanning = false;
  Completer<void>? _scanWake;

  /// Emits a route's device ID when its BLE fallback candidate readiness may
  /// have changed (scan hit, bridge identity learned, or leg switch).
  Stream<String> get fallbackReadinessChanges => _readinessChanges.stream;

  /// Current BLE fallback candidate readiness for [deviceId].
  BleFallbackReadiness fallbackReadinessFor(String deviceId) {
    final route = _routes[deviceId];
    if (route == null) {
      return const BleFallbackReadiness(verifiedCount: 0, unverifiedCount: 0);
    }
    final candidates = _bleCandidatesFor(route, deviceId, allowDeviceId: false);
    var verified = 0;
    var unverified = 0;
    for (final bleId in candidates) {
      if (_isBleCandidateVerified(route, bleId)) {
        verified++;
      } else {
        unverified++;
      }
    }
    return BleFallbackReadiness(
      verifiedCount: verified,
      unverifiedCount: unverified,
      bridgeId: route.bridgeId,
      activeLeg: activeLegFor(deviceId),
    );
  }

  bool _isBleCandidateVerified(_Route route, String bleId) {
    final knownId = route.bridgeId;
    if (knownId == null || knownId.isEmpty) return false;
    if (_ff16VerifiedBridgeIds[bleId] == knownId) return true;
    final hit = _scanHits[bleId];
    if (hit != null &&
        hit.fromBle &&
        _matchesBridgeServiceData(hit.result, knownId)) {
      return true;
    }
    return false;
  }

  static bool _matchesBridgeServiceData(BleScanResult result, String bridgeId) {
    if (result.serviceData.isEmpty || bridgeId.isEmpty) return false;
    final prefix = bridgeId.length >= 8 ? bridgeId.substring(0, 8) : bridgeId;
    final expected = utf8.encode('WMB1$prefix');
    for (final entry in result.serviceData.entries) {
      final key = entry.key.toLowerCase();
      if (key != wmrBridgeServiceUuid && key != 'ff10' && key != '0xff10') {
        continue;
      }
      final bytes = entry.value;
      if (bytes.length < expected.length) continue;
      var matches = true;
      for (var i = 0; i < expected.length; i++) {
        if (bytes[i] != expected[i]) {
          matches = false;
          break;
        }
      }
      if (matches) return true;
    }
    return false;
  }

  void _notifyReadiness([String? deviceId]) {
    if (_disposed || _readinessChanges.isClosed) return;
    if (deviceId != null) {
      _readinessChanges.add(deviceId);
      return;
    }
    for (final id in _routes.keys) {
      _readinessChanges.add(id);
    }
  }

  /// The stable bridge id learned for [deviceId], when one is known.
  ///
  /// [deviceId] may be a TCP endpoint id (`host:port`) or a BLE device id.
  String? bridgeIdFor(String deviceId) => _bridgeIdForDevice(deviceId);

  /// Which leg currently carries [deviceId], or null when the bridge is not
  /// connected.
  ///
  /// A leg switch keeps the connection state `connected`, so a host that
  /// shows the active leg should sample this instead of waiting for a state
  /// change.
  CompositeLeg? activeLegFor(String deviceId) =>
      switch (_routes[deviceId]?.active) {
        _Lane.tcp => CompositeLeg.tcp,
        _Lane.ble => CompositeLeg.ble,
        null => null,
      };

  /// The BLE device id currently associated with [deviceId]'s route, or null
  /// when no BLE leg is active or being dialled.
  String? bleDeviceIdFor(String deviceId) => _routes[deviceId]?.bleDeviceId;

  /// The link-switch timeline of [deviceId]'s route, or null before the
  /// bridge has been connected through this composite.
  ///
  /// The values are microseconds on [clock]: the top-level `<mark>_us`
  /// keys of the most recent episode, null before a mark landed, plus that
  /// episode's dial-attempt count ([LinkTimeline.toJson] names the keys),
  /// and an `episodes` list carrying the same keys for the last finished
  /// episodes, oldest first — a later switch does not erase them. When the
  /// route's BLE leg can report its GATT steps
  /// ([BleSubscribeTimelineSource]), the map also carries them as a
  /// `ble_subscribe` entry: the connect start, service discovery done, the
  /// FF14 CCCD write, the first FF14 notification after it, the
  /// disconnect, and the adapter's radio off/on, in microseconds on the
  /// BLE transport's own clock — not [clock] — with the same null-before-
  /// landed reading. The Debug screen renders its "Last link switch" row
  /// from the top-level marks and the diagnostics bundle carries the map
  /// verbatim. Hosts only sample: the composite keeps recording.
  Map<String, Object?>? linkTimelineFor(String deviceId) {
    final route = _routes[deviceId];
    if (route == null) return _closedTimelines[deviceId]?.snapshot;
    final bleId = route.bleDeviceId;
    // A pattern rather than an `is` test: the interface sits outside the
    // [BleTransport] hierarchy, so a type test alone does not promote the
    // leg to it.
    final subscribe = switch (ble) {
      BleSubscribeTimelineSource source when bleId != null =>
        source.subscribeTimelineFor(bleId),
      _ => null,
    };
    if (subscribe == null) return route.timeline.snapshot;
    return {...route.timeline.snapshot, 'ble_subscribe': subscribe};
  }

  @override
  Stream<BleScanResult> scan({List<String> withServices = const []}) {
    _ensureUsable();
    late final StreamController<BleScanResult> controller;
    final subscriptions = <StreamSubscription<BleScanResult>>[];
    final seenIds = <String>{};
    final seenBridgeIds = <String>{};
    var sourcesDone = 0;

    void add(BleScanResult result, {required bool fromBle}) {
      _scanHits[result.deviceId] = _ScanHit(result, fromBle: fromBle);
      if (fromBle) {
        _wakeScanWaiters();
        _notifyReadiness();
        if (prewarmBleStandby) {
          for (final route in _routes.values) {
            _maybePrewarmBle(route);
          }
        }
      }
      final bridgeId = _bridgeIdForDevice(result.deviceId);
      if (bridgeId != null && !seenBridgeIds.add(bridgeId)) return;
      if (!seenIds.add(result.deviceId)) return;
      if (!controller.isClosed) controller.add(result);
    }

    void done() {
      sourcesDone++;
      if (sourcesDone == 2) {
        _scanning = false;
        _wakeScanWaiters();
        if (!controller.isClosed) unawaited(controller.close());
      }
    }

    void failed(Object error, StackTrace stackTrace) {
      if (!controller.isClosed) controller.addError(error, stackTrace);
    }

    controller = StreamController<BleScanResult>(
      onListen: () {
        _scanning = true;
        try {
          subscriptions.add(
            tcp
                .scan(withServices: withServices)
                .listen(
                  (result) => add(result, fromBle: false),
                  onError: failed,
                  onDone: done,
                ),
          );
        } catch (error, stackTrace) {
          failed(error, stackTrace);
          done();
        }
        try {
          subscriptions.add(
            ble
                .scan(withServices: withServices)
                .listen(
                  (result) => add(result, fromBle: true),
                  onError: failed,
                  onDone: done,
                ),
          );
        } catch (error, stackTrace) {
          failed(error, stackTrace);
          done();
        }
      },
      onCancel: () async {
        _scanning = false;
        _wakeScanWaiters();
        for (final subscription in subscriptions) {
          await subscription.cancel();
        }
        subscriptions.clear();
      },
    );
    return controller.stream;
  }

  @override
  Future<void> stopScan() async {
    _ensureUsable();
    _scanning = false;
    _wakeScanWaiters();
    await tcp.stopScan();
    await ble.stopScan();
  }

  @override
  Future<void> connect(String deviceId) async {
    _ensureUsable();
    final route = _ensureRoute(deviceId);
    if (route.switching) {
      // A failover or loss is already changing this route. Wait for it so an
      // explicit reconnect is not swallowed while the old subscriptions are
      // being detached.
      final done = route.switchingDone;
      if (done != null) await done.future;
      if (route.state == BleConnectionState.connected || route.switching) {
        return;
      }
    }
    if (route.state == BleConnectionState.connected) return;
    route.intentional = false;
    route.switching = true;
    // Publish the completer like the failover and recovery paths do, so an
    // upgrade probe that finishes mid-connect can wait for this switch to
    // release the route before it decides who owns its socket.
    final switchingDone = route.switchingDone = Completer<void>();
    _setState(route, BleConnectionState.connecting);
    Object? tcpError;
    StackTrace? tcpStack;
    Object? bleError;
    StackTrace? bleStack;
    try {
      final tcpCandidates = _tcpCandidatesFor(route, deviceId);
      if (tcpCandidates.isNotEmpty) {
        route.tcpCandidates.addAll(tcpCandidates);
        try {
          final id = await _tryTcp(route, tcpCandidates);
          if (id != null) {
            // A redial after a failover that never landed closes that
            // episode: a recovery on the redial lane, not an attempt.
            final recovering = route.timeline.awaitsRecovery;
            await _activateTcp(route, id);
            if (recovering) {
              route.timeline.onRecovery(clock.nowUs, lane: 'redial');
            }
            return;
          }
        } catch (error, stackTrace) {
          tcpError = error;
          tcpStack = stackTrace;
          if (error is WmrWsAuthException &&
              error.failure == WmrWsAuthFailure.unverifiedBridge) {
            _notifyUnverifiedBridge(error, route, deviceId);
          }
        }
      }

      var bleCandidates = _bleCandidatesFor(
        route,
        deviceId,
        allowDeviceId: tcpCandidates.isEmpty,
      );
      if (bleCandidates.isEmpty &&
          tcpCandidates.isNotEmpty &&
          _scanning &&
          bleScanWait > Duration.zero) {
        // The scan may still be running: a fast TCP refusal can beat the
        // radio, and without a candidate the failover is impossible.
        await _awaitBleScanHit(bleScanWait);
        bleCandidates = _bleCandidatesFor(
          route,
          deviceId,
          allowDeviceId: false,
        );
      }
      for (final bleId in bleCandidates) {
        final requireIdentity =
            route.bridgeId != null &&
            _ff16VerifiedBridgeIds[bleId] != route.bridgeId;
        try {
          await _connectBle(route, bleId, requireIdentity: requireIdentity);
          await _activateBle(route);
          return;
        } catch (error, stackTrace) {
          if (route.bleDeviceId == bleId) await _rejectBle(route);
          bleError = error;
          bleStack = stackTrace;
        }
      }
    } finally {
      route.switching = false;
      _kickUpgrade(route);
      if (identical(route.switchingDone, switchingDone)) {
        route.switchingDone = null;
      }
      if (!switchingDone.isCompleted) switchingDone.complete();
      _kickFallback(route);
      _maybePrewarmBle(route);
    }

    _setState(route, BleConnectionState.disconnected);
    if (bleError != null) {
      Error.throwWithStackTrace(bleError, bleStack ?? StackTrace.current);
    }
    if (tcpError != null) {
      Error.throwWithStackTrace(tcpError, tcpStack ?? StackTrace.current);
    }
    throw StateError('No transport for $deviceId');
  }

  @override
  Future<void> disconnect(String deviceId) async {
    final route = _routes.remove(deviceId);
    if (route == null) return;
    _closedTimelines[deviceId] = route.timeline;
    route.intentional = true;
    route.prewarmCancelled = true;
    route.cancelFallbackScan();
    _wakeScanWaiters();
    try {
      _stopUpgrade(route);
      // Do not await these cancels: a transport's connection-state stream can
      // defer cancellation until a later delivery turn, which would make an
      // explicit Disconnect look stuck.
      final tcpSub = route.tcpStateSub;
      final bleSub = route.bleStateSub;
      route.tcpStateSub = null;
      route.bleStateSub = null;
      route.tcpStateId = null;
      route.bleStateId = null;
      unawaited(tcpSub?.cancel());
      unawaited(bleSub?.cancel());
      route.cancelBleTeardowns();
      route.cancelEchoDrain();
      await _disableBleNotifications(route, timeout: bleUnsubscribeTimeout);

      final channels = List<_Channel>.of(route.channels);
      route.channels.clear();
      for (final channel in channels) {
        await channel.close();
      }

      final tcpId = route.tcpDeviceId;
      final bleId = route.bleDeviceId ?? route.prewarmBleId;
      if (tcpId != null) {
        try {
          await tcp.disconnect(tcpId);
        } catch (_) {
          // A link that already dropped needs no further teardown.
        }
      }
      if (bleId != null) {
        await _disconnectBleBounded(bleId);
      }
      route.active = null;
      _setState(route, BleConnectionState.disconnected);
    } finally {
      route.intentional = false;
      if (!route.states.isClosed) await route.states.close();
    }
  }

  /// Turns this client's BLE stream notifications off and keeps the link.
  ///
  /// A host moving a bridge to Wi-Fi calls this instead of [disconnect]: this
  /// client's FF11/FF12/FF14 CCCD notifications are turned off (0x0000), the
  /// open streams are detached and the TCP leg is closed, but [ble] is never
  /// told to disconnect. The bonded GATT link therefore survives a Wi-Fi
  /// connect or a tab switch; a later [connect] re-subscribes over it, and
  /// only an explicit [disconnect] or [dispose] drops it.
  Future<void> suspendBleStreams(String deviceId) async {
    final route = _routes[deviceId];
    if (route == null) return;
    route.prewarmCancelled = true;
    _stopUpgrade(route);
    final tcpSub = route.tcpStateSub;
    route.tcpStateSub = null;
    route.tcpStateId = null;
    unawaited(tcpSub?.cancel());
    route.cancelBleTeardowns();
    route.cancelEchoDrain();
    await _disableBleNotifications(route, timeout: bleUnsubscribeTimeout);

    final channels = List<_Channel>.of(route.channels);
    for (final channel in channels) {
      // An upgrade's FF15 drain can outlive the switch to Wi-Fi; cancel it
      // with the channel teardown so it cannot release a ref a later
      // re-attached subscription owns.
      await channel.dropBleDrain();
      await channel.detach();
    }

    final tcpId = route.tcpDeviceId;
    route.tcpDeviceId = null;
    if (tcpId != null) {
      try {
        await tcp.disconnect(tcpId);
      } catch (_) {
        // A link that already dropped needs no further teardown.
      }
    }
    // Deliberately no `ble.disconnect`: the bonded link stays up so the
    // bridge keeps seeing the phone.
    if (route.bleDeviceId != null) route.active = _Lane.ble;
  }

  @override
  Stream<BleConnectionState> connectionState(String deviceId) async* {
    if (_disposed) {
      yield BleConnectionState.disconnected;
      return;
    }
    final route = _ensureRoute(deviceId);
    yield route.state;
    yield* route.states.stream;
  }

  @override
  Future<List<BleServiceInfo>> discoverServices(String deviceId) {
    final active = _requireActive(deviceId);
    return active.transport.discoverServices(active.deviceId);
  }

  @override
  Stream<BleNotification> subscribe(
    String deviceId,
    String serviceUuid,
    String characteristicUuid,
  ) {
    final route = _routes[deviceId];
    if (route == null || route.active == null) {
      throw StateError('Device $deviceId is not connected');
    }
    final channel = _Channel(
      route,
      serviceUuid.toLowerCase(),
      characteristicUuid.toLowerCase(),
    );
    route.channels.add(channel);
    return channel.stream;
  }

  @override
  Future<void> unsubscribe(
    String deviceId,
    String serviceUuid,
    String characteristicUuid,
  ) {
    final active = _requireActive(deviceId);
    return active.transport.unsubscribe(
      active.deviceId,
      serviceUuid,
      characteristicUuid,
    );
  }

  @override
  Future<Uint8List> read(
    String deviceId,
    String serviceUuid,
    String characteristicUuid,
  ) {
    final active = _requireActive(deviceId);
    return active.transport.read(
      active.deviceId,
      serviceUuid,
      characteristicUuid,
    );
  }

  @override
  Future<void> write(
    String deviceId,
    String serviceUuid,
    String characteristicUuid,
    Uint8List value, {
    bool withoutResponse = false,
  }) {
    final active = _requireActive(deviceId);
    final route = _routes[deviceId];
    final echo =
        route != null &&
        identical(active.transport, ble) &&
        characteristicUuid.toLowerCase() == wmrBridgeEchoCharUuid;
    if (echo) route.echoRequestSent();
    return active.transport.write(
      active.deviceId,
      serviceUuid,
      characteristicUuid,
      value,
      withoutResponse: withoutResponse,
    );
  }

  @override
  Future<BleConnectionInfo> connectionInfo(String deviceId) {
    final active = _requireActive(deviceId);
    return active.transport.connectionInfo(active.deviceId);
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    final routes = _routes.values.toList();
    for (final entry in _routes.entries) {
      _closedTimelines[entry.key] = entry.value.timeline;
    }
    _routes.clear();
    for (final route in routes) {
      route.intentional = true;
      route.prewarmCancelled = true;
      route.cancelFallbackScan();
      _stopUpgrade(route);
      final tcpSub = route.tcpStateSub;
      final bleSub = route.bleStateSub;
      route.tcpStateSub = null;
      route.bleStateSub = null;
      route.tcpStateId = null;
      route.bleStateId = null;
      unawaited(tcpSub?.cancel());
      unawaited(bleSub?.cancel());
      route.cancelBleTeardowns();
      route.cancelEchoDrain();
      await _disableBleNotifications(route, timeout: bleUnsubscribeTimeout);
      final channels = List<_Channel>.of(route.channels);
      route.channels.clear();
      for (final channel in channels) {
        await channel.close();
      }
      final tcpId = route.tcpDeviceId;
      final bleId = route.bleDeviceId ?? route.prewarmBleId;
      if (tcpId != null) {
        try {
          await tcp.disconnect(tcpId);
        } catch (_) {}
      }
      if (bleId != null) {
        await _disconnectBleBounded(bleId);
      }
      if (!route.states.isClosed) await route.states.close();
    }
    _wakeScanWaiters();
    if (!_readinessChanges.isClosed) await _readinessChanges.close();
    if (!_tcpReceipts.isClosed) await _tcpReceipts.close();
    await tcp.dispose();
    if (disposeBle) await ble.dispose();
  }

  void _ensureUsable() {
    if (_disposed) throw StateError('CompositeBleTransport is disposed');
  }

  _Route _ensureRoute(String deviceId) => _routes.putIfAbsent(
    deviceId,
    () => _Route(
      deviceId,
      tcp,
      ble,
      clock,
      onFirstTcpRecord: () {
        if (!_disposed && !_tcpReceipts.isClosed) _tcpReceipts.add(deviceId);
      },
      notifyUnsupported: (id, characteristic) =>
          onNotifyUnsupported?.call(id, characteristic),
    ),
  );

  ({BleTransport transport, String deviceId}) _requireActive(String deviceId) {
    final route = _routes[deviceId];
    final lane = route?.active;
    final activeId = route?.deviceIdFor(lane);
    final transport = route?.transportFor(lane);
    if (route == null ||
        lane == null ||
        activeId == null ||
        transport == null) {
      throw StateError('Device $deviceId is not connected');
    }
    return (transport: transport, deviceId: activeId);
  }

  List<String> _tcpCandidatesFor(_Route route, String deviceId) {
    final ids = <String>{};
    final current = route.tcpDeviceId;
    if (current != null) ids.add(current);
    final lastWorking = route.lastWorkingTcpDeviceId;
    if (lastWorking != null && route.tcpCandidates.contains(lastWorking)) {
      ids.add(lastWorking);
    }
    ids.addAll(route.tcpCandidates);
    if (tcp.endpointFor(deviceId) != null) ids.add(deviceId);
    return ids.toList();
  }

  List<String> _orderedTcpCandidates(_Route route) {
    final primary = route.lastWorkingTcpDeviceId;
    if (primary == null || !route.tcpCandidates.contains(primary)) {
      return route.tcpCandidates.toList();
    }
    return [
      primary,
      for (final id in route.tcpCandidates)
        if (id != primary) id,
    ];
  }

  Future<String?> _tryTcp(
    _Route route,
    List<String> candidates, {
    Duration? budget,
  }) async {
    final probeBudget = budget ?? tcpProbeBudget;
    if (candidates.isEmpty) return null;
    if (probeBudget <= Duration.zero) return null;
    if (!await _lanAvailable()) return null;
    Object? lastError;
    StackTrace? lastStack;
    final stopwatch = Stopwatch()..start();
    var left = candidates.length;
    for (final id in candidates) {
      final remaining = probeBudget - stopwatch.elapsed;
      if (remaining <= Duration.zero) break;
      // Give each non-last candidate up to [tcpCandidateShareCap] when enough
      // budget remains, so a slow-but-healthy primary is not starved to an
      // equal sub-slice (e.g. 150 ms of a 300 ms upgrade budget with two
      // candidates) while a dead primary is still cut short so secondary
      // candidates remain reachable. When [remaining] is at or below the cap
      // (or the cap is non-positive), share evenly. The last candidate is
      // exempt and keeps the whole remaining budget.
      var slice = remaining;
      if (left > 1) {
        if (tcpCandidateShareCap > Duration.zero) {
          slice = remaining > tcpCandidateShareCap
              ? tcpCandidateShareCap
              : remaining ~/ left;
        } else {
          slice = remaining ~/ left;
        }
      }
      left--;
      route.tcpCandidates.add(id);
      // Each attempt owns its dial. A transport can hand a later probe the
      // same in-flight connection, so the cleanup of an abandoned dial must
      // not close one that has since been taken over.
      final dial = ++route.tcpDialSeq;
      route.tcpDials[id] = dial;
      final pending = tcp.connect(id);
      try {
        await pending.timeout(slice);
        if (route.tcpDials[id] == dial) route.tcpDials.remove(id);
        route.tcpDeviceId = id;
        _rememberBridge(route, tcp.helloFor(id)?.bridgeId);
        return id;
      } on TimeoutException {
        final timeoutError = TimeoutException(
          'TCP connect to $id took longer than ${slice.inMilliseconds} ms',
          slice,
        );
        if (_shouldReplaceTcpError(lastError, timeoutError)) {
          lastError = timeoutError;
          lastStack = StackTrace.current;
        }
        // The budget is authoritative: the slice expired, so this attempt is
        // abandoned now. A transport hands a later dial the same in-flight
        // session, and one left open would make every following tick join it
        // instead of issuing a fresh connect, so tear the abandoned session
        // down at once — but only when no later probe has joined this dial
        // (it owns the candidate now) and the route did not adopt it (a live
        // upgrade must not be torn down). `tcpDeviceId` names the candidate
        // whose session the route owns — one it is live on, or one a landed
        // probe named for a later switch to adopt — and every path that
        // leaves the lane, loses the named session, or drops the route
        // clears the pointer with it, so it never names a dead session here.
        unawaited(pending.catchError((Object _) {}));
        if (route.tcpDials[id] == dial && route.tcpDeviceId != id) {
          route.tcpDials.remove(id);
          try {
            await tcp.disconnect(id);
          } catch (_) {
            // The abandoned session may already be gone.
          }
        }
        // If an earlier host on a multi-host endpoint already failed with an
        // identity or auth refusal before a later host timed out, surface that
        // refusal instead of letting the timeout hide it.
        final priorAuth = tcp.lastAuthFailureFor(id);
        if (priorAuth != null && _shouldReplaceTcpError(lastError, priorAuth)) {
          lastError = priorAuth;
          lastStack = StackTrace.current;
        }
      } catch (error, stackTrace) {
        if (route.tcpDials[id] == dial) route.tcpDials.remove(id);
        // An identity or auth refusal outranks a later candidate's timeout or
        // connection error so an unreachable last host cannot hide it.
        if (_shouldReplaceTcpError(lastError, error)) {
          lastError = error;
          lastStack = stackTrace;
        }
      }
    }
    if (lastError != null) {
      Error.throwWithStackTrace(lastError, lastStack ?? StackTrace.current);
    }
    throw StateError('No TCP endpoint answered');
  }

  Future<bool> _lanAvailable() async {
    final probe = lanAvailable;
    if (probe == null) return true;
    try {
      return await probe();
    } catch (_) {
      // A platform that cannot answer must not disable TCP.
      return true;
    }
  }

  List<String> _bleCandidatesFor(
    _Route route,
    String deviceId, {
    required bool allowDeviceId,
  }) {
    final candidates = <String>[];
    void add(String id) {
      if (candidates.contains(id) ||
          route.mismatchedBleIds.contains(id) ||
          _claimedByOtherRoute(id, route)) {
        return;
      }
      candidates.add(id);
    }

    final current = route.bleDeviceId;
    if (current != null) {
      add(current);
    }
    final lastBle = route.lastBleDeviceId;
    if (lastBle != null) {
      add(lastBle);
    }
    if (allowDeviceId) add(deviceId);
    final hits = _scanHits.values.where((hit) => hit.fromBle).toList()
      ..sort(
        (a, b) => (b.result.rssi ?? -1000).compareTo(a.result.rssi ?? -1000),
      );
    for (final hit in hits) {
      add(hit.result.deviceId);
    }
    return candidates;
  }

  bool _claimedByOtherRoute(String deviceId, _Route route) =>
      _routes.values.any(
        (other) =>
            !identical(other, route) &&
            (other.deviceId == deviceId ||
                other.bleDeviceId == deviceId ||
                other.tcpDeviceId == deviceId),
      );

  Future<void> _connectBle(
    _Route route,
    String bleId, {
    bool requireIdentity = false,
    bool isPrewarm = false,
  }) async {
    route.bleDeviceId = bleId;
    // Some stacks refuse a GATT connect while a scan is running. The hits
    // already seen stay in `_scanHits`. Skip stopScan when idle or prewarming
    // (for prewarm, the readiness listener stops the proactive scan once FF16
    // promotes to ready, and keeps scanning if FF16 mismatches).
    if (!isPrewarm && _scanning) {
      await ble.stopScan();
    }
    final state = await ble.connectionState(bleId).first;
    if (state != BleConnectionState.connected) {
      await ble.connect(bleId);
    }
    if (isPrewarm &&
        (_disposed || route.intentional || route.prewarmCancelled)) {
      return;
    }
    final endpoint = await _readBleEndpoint(bleId, route: route);
    final knownId = route.bridgeId;
    if (knownId != null) {
      if (endpoint != null && endpoint.bridgeId != knownId) {
        route.mismatchedBleIds.add(bleId);
        await _rejectBle(route);
        _notifyReadiness(route.deviceId);
        throw StateError(
          'BLE device $bleId is bridge ${endpoint.bridgeId}, expected $knownId',
        );
      }
      if (endpoint == null && requireIdentity) {
        if (!_isBleCandidateVerified(route, bleId)) {
          route.mismatchedBleIds.add(bleId);
        }
        await _rejectBle(route);
        _notifyReadiness(route.deviceId);
        throw StateError(
          'BLE device $bleId did not identify its bridge; refusing to switch',
        );
      }
    }
    _watchBle(route);
    route.lastBleDeviceId = bleId;
    if (endpoint != null) {
      _rememberBridge(route, endpoint.bridgeId);
      if (isPrewarm || route.tcpCandidates.isNotEmpty) {
        // Never block _activateBle / FF14 subscribe on FF13 token reads
        // when TCP candidates already exist or during warm standby prewarm.
        route.pendingBleEndpoint = endpoint;
        if (!isPrewarm) {
          _startUpgrade(route);
        }
      } else {
        await _learnBleEndpoint(route, endpoint);
      }
    } else if (!isPrewarm) {
      _startUpgrade(route);
    }
  }

  Future<void> _rejectBle(_Route route) async {
    final bleSub = route.bleStateSub;
    route.bleStateSub = null;
    route.bleStateId = null;
    unawaited(bleSub?.cancel());
    final bleId = route.bleDeviceId;
    route.bleDeviceId = null;
    if (bleId == null) return;
    await _disconnectBleBounded(bleId);
  }

  Future<void> _disconnectBleBounded(String bleId) async {
    try {
      final op = ble.disconnect(bleId);
      unawaited(op.catchError((Object _) {}));
      if (bleUnsubscribeTimeout > Duration.zero) {
        await op.timeout(bleUnsubscribeTimeout, onTimeout: () {});
      } else {
        await op;
      }
    } catch (_) {
      // The failed or stalled probe needs no further teardown.
    }
  }

  void _maybePrewarmBle(_Route route) {
    if (!prewarmBleStandby || _disposed || route.intentional) return;
    if (route.active != _Lane.tcp || route.switching) return;
    if (route.bleDeviceId != null || route.prewarmFuture != null) return;
    final candidates = _bleCandidatesFor(
      route,
      route.deviceId,
      allowDeviceId: false,
    );
    String? chosen;
    for (final id in candidates) {
      if (route.failedPrewarmBleIds.contains(id)) continue;
      if (_isBleCandidateVerified(route, id)) {
        chosen = id;
        break;
      }
    }
    if (chosen == null && route.bridgeId != null) {
      for (final id in candidates) {
        if (route.failedPrewarmBleIds.contains(id)) continue;
        chosen = id;
        break;
      }
    }
    if (chosen == null) return;
    route.prewarmCancelled = false;
    route.prewarmBleId = chosen;
    route.prewarmFuture = _runPrewarm(route, chosen);
  }

  Future<void> _runPrewarm(_Route route, String bleId) async {
    try {
      if (_disposed || route.intentional || route.prewarmCancelled) return;
      final requireIdentity =
          route.bridgeId != null &&
          _ff16VerifiedBridgeIds[bleId] != route.bridgeId;
      await _connectBle(
        route,
        bleId,
        requireIdentity: requireIdentity,
        isPrewarm: true,
      );
      if (_disposed || route.intentional || route.prewarmCancelled) {
        if (route.bleDeviceId == bleId) {
          await _rejectBle(route);
        } else {
          await _disconnectBleBounded(bleId);
        }
        return;
      }
    } catch (_) {
      route.failedPrewarmBleIds.add(bleId);
      if (route.bleDeviceId == bleId) await _rejectBle(route);
    } finally {
      if (route.prewarmBleId == bleId) {
        route.prewarmBleId = null;
        route.prewarmFuture = null;
      }
      if (!_disposed &&
          !route.intentional &&
          !route.prewarmCancelled &&
          route.active == _Lane.tcp &&
          route.bleDeviceId == null &&
          !route.switching) {
        _maybePrewarmBle(route);
      }
    }
  }

  Future<void> _activateTcp(_Route route, String tcpId) async {
    route.tcpDeviceId = tcpId;
    _rememberBridge(route, tcp.helloFor(tcpId)?.bridgeId);
    _watchTcp(route);
    final from = route.active;
    try {
      await _switchChannels(route, _Lane.tcp);
    } catch (error) {
      // The switch failed partway, so the route must not keep a
      // half-attached lane. Restore the lane it came from; the upgrade
      // timer is still armed, so the next tick retries. The route must
      // also stop naming the candidate: it is no longer heading onto TCP,
      // and a session that later dies on its own would leave the pointer
      // naming a dead session, which the teardown guard would read as
      // adoption. The landed session stays with the transport, so the
      // next dial still joins it instead of dialing fresh.
      await _restoreLane(route, from);
      route.tcpDeviceId = null;
      rethrow;
    }
    route.lastWorkingTcpDeviceId = tcpId;
    route.resetAuthBackoff();
    route.resetIdentityBackoff();
    _stopUpgrade(route);
    _setState(route, BleConnectionState.connected);
    _notifyReadiness(route.deviceId);
  }

  /// Undoes a lane switch that failed partway: every live channel is
  /// detached from whatever it half-attached to, the route is named [to]
  /// again, and every channel re-subscribes there, so the leg it fell back
  /// to keeps delivering. A re-subscribe that also fails forwards its error
  /// to the channel's stream instead of leaving a half-attached one behind.
  Future<void> _restoreLane(_Route route, _Lane? to) async {
    final live = route.channels.where((channel) => channel.isLive).toList();
    for (final channel in live) {
      try {
        await channel.detach();
      } catch (_) {
        // The subscription was already given up; the re-attach below
        // replaces it.
      }
    }
    route.active = to;
    for (final channel in live) {
      channel.attach();
    }
  }

  Future<void> _activateBle(_Route route) async {
    _watchBle(route);
    await _switchChannels(route, _Lane.ble);
    _startUpgrade(route);
    _setState(route, BleConnectionState.connected);
    _notifyReadiness(route.deviceId);
    final pending = route.pendingBleEndpoint;
    if (pending != null && !_disposed && !route.intentional) {
      route.pendingBleEndpoint = null;
      unawaited(_learnBleEndpoint(route, pending));
    }
  }

  /// Runs the FF16-triggered upgrade kick once the switch that activated BLE
  /// has released `route.switching`. Kicking inside [_activateBle] would hit
  /// the guard in [_attemptUpgrade] while that switch still holds the route.
  void _kickUpgrade(_Route route) {
    if (!route.upgradeNow) return;
    route.upgradeNow = false;
    if (route.active != _Lane.ble) return;
    // An FF16 endpoint document names the LAN hosts during the BLE dial, so
    // try them at once instead of waiting for the first periodic tick. A
    // failed attempt leaves the timer to keep retrying.
    unawaited(_attemptUpgrade(route));
  }

  Future<void> _switchChannels(_Route route, _Lane to) async {
    final currentId = route.deviceIdFor(route.active);
    final nextId = route.deviceIdFor(to);
    if (route.active == to && currentId == nextId) return;

    final live = route.channels.where((channel) => channel.isLive).toList();
    // FF15 echo replies to pings already written on BLE can land after the
    // route moves to TCP. Keep that subscription (and its CCCD) open until the
    // answers drain instead of cancelling it here.
    final draining = <_Channel>[];
    if (to == _Lane.tcp && route.active == _Lane.ble) {
      for (final channel in live) {
        if (channel.isEcho) draining.add(channel);
      }
    }
    if (to == _Lane.tcp) {
      unawaited(
        _disableBleNotifications(
          route,
          keep: draining.map((channel) => channel.refKey).toSet(),
        ),
      );
    }
    final handedOff = <_Channel, StreamSubscription<BleNotification>>{};
    try {
      for (final channel in live) {
        if (!draining.contains(channel)) {
          await channel.detach();
          continue;
        }
        // Every handoff drains on its own subscription. A route that returns
        // to BLE and leaves again before the answers land must not lose the
        // first handoff to the second: each one cancels only what it owns.
        // Cancelled inside entry.key.drainBle() in the finally block below.
        // ignore: cancel_subscriptions
        final subscription = channel.handOffBleToDrain();
        if (subscription != null) handedOff[channel] = subscription;
      }
      route.active = to;
      for (final channel in live) {
        channel.attach();
      }
    } finally {
      // A later channel's detach can fail the switch after some echo
      // subscriptions were already handed off to the drain. The rollback
      // re-attaches the channels but never cancels a drain, so schedule each
      // handoff's drain here: it cancels its own subscription and releases
      // the CCCD it kept once the answers land or the window expires,
      // instead of leaving an orphan next to the re-attach.
      for (final entry in handedOff.entries) {
        unawaited(entry.key.drainBle(route, entry.value, echoDrainTimeout));
      }
    }
  }

  Future<void> _disableBleNotifications(
    _Route route, {
    Set<String> keep = const {},
    Duration? timeout,
  }) async {
    final bleId = route.bleDeviceId;
    final keys = route.bleRefs.keys.toList();
    final toDisable = <String>[];
    for (final key in keys) {
      if (!keep.contains(key)) {
        route.bleRefs.remove(key);
        toDisable.add(key);
      }
    }
    if (bleId == null || toDisable.isEmpty) return;

    final epoch = route.bleTeardownEpoch;
    final done = Completer<void>();
    Timer? timer;
    void cancelTeardown() {
      timer?.cancel();
      timer = null;
      if (!done.isCompleted) done.complete();
    }

    route.bleTeardownCancels.add(cancelTeardown);
    if (timeout != null) {
      if (timeout > Duration.zero) {
        timer = Timer(timeout, () {
          timer = null;
          if (!done.isCompleted) done.complete();
        });
      } else {
        done.complete();
      }
    }

    unawaited(() async {
      try {
        for (final key in toDisable) {
          if (done.isCompleted || _disposed) break;
          if (route.bleTeardownEpoch != epoch) break;
          if ((route.bleRefs[key] ?? 0) > 0) continue;
          final separator = key.indexOf('|');
          if (separator < 0) continue;
          final service = key.substring(0, separator);
          final characteristic = key.substring(separator + 1);
          try {
            final unsub = ble.unsubscribe(bleId, service, characteristic);
            unawaited(unsub.catchError((Object _) {}));
            await Future.any([unsub, done.future]);
          } catch (_) {
            // The BLE link may already be gone; its CCC went with it.
          }
        }
      } finally {
        route.bleTeardownCancels.remove(cancelTeardown);
        cancelTeardown();
      }
    }());

    await done.future;
  }

  void _watchTcp(_Route route) {
    final id = route.tcpDeviceId;
    if (id == null) return;
    if (route.tcpStateSub != null && route.tcpStateId == id) return;
    unawaited(route.tcpStateSub?.cancel());
    route.tcpStateId = id;
    route.tcpStateSub = tcp.connectionState(id).listen((state) {
      if (_disposed || route.intentional) return;
      if (route.tcpDeviceId != id) return;
      // The stream yields the current state on subscribe, which can land
      // before the switch that activated this leg has named it active. Keep
      // the loss so the switch can retry the failover when it releases the
      // route.
      final lost = state == BleConnectionState.disconnected;
      // The first report outside a switch or upgrade is the detection. While a
      // switch or upgrade activation holds the route, the composite may be
      // closing the stalled leg itself or still activating TCP, and that echo
      // must not move the mark past the failover it began or prematurely
      // archive the active episode before `onUpgradeOutcome` runs.
      if (lost && !route.tcpLost && !route.switching && !route.upgrading) {
        route.timeline.onStallDetected(clock.nowUs);
      }
      route.tcpLost = lost;
      if (route.tcpLost &&
          route.active == _Lane.tcp &&
          !route.switching &&
          !route.upgrading) {
        unawaited(_fallbackToBle(route));
      } else if (route.tcpLost && !route.switching && !route.upgrading) {
        // The named session died while the route was neither live on it
        // nor switching onto it (a rollback left BLE active, or a landed
        // probe named a candidate the route never adopted). Nothing will
        // consume the pointer for this loss, and it must not outlive the
        // session it names: a stale `tcpDeviceId` would read as adoption
        // in `_tryTcp`'s teardown guard and keep a later abandoned dial
        // alive past its slice instead of letting the next tick dial
        // fresh. A switch or upgrade still in flight may adopt the named
        // session, so its own release keeps the pointer for the failover.
        route.tcpDeviceId = null;
      }
    }, onError: (Object _) {});
  }

  void _watchBle(_Route route) {
    final id = route.bleDeviceId;
    if (id == null) return;
    if (route.bleStateSub != null && route.bleStateId == id) return;
    unawaited(route.bleStateSub?.cancel());
    route.bleStateId = id;
    route.bleStateSub = ble.connectionState(id).listen((state) {
      if (_disposed || route.intentional) return;
      if (state == BleConnectionState.disconnected) {
        if (route.active == _Lane.ble) {
          unawaited(_recoverFromBleDrop(route));
        } else if (route.active == _Lane.tcp && route.bleDeviceId == id) {
          _clearStandbyBle(route, id);
        }
      }
    }, onError: (Object _) {});
  }

  void _clearStandbyBle(_Route route, String id) {
    if (route.bleDeviceId != id) return;
    final bleSub = route.bleStateSub;
    route.bleStateSub = null;
    route.bleStateId = null;
    unawaited(bleSub?.cancel());
    route.bleDeviceId = null;
    route.pendingBleEndpoint = null;
  }

  Future<void> _fallbackToBle(_Route route) async {
    if (_disposed || route.intentional || route.switching) return;
    route.tcpLost = false;
    route.switching = true;
    final switchingDone = route.switchingDone = Completer<void>();
    route.timeline.onFailoverBegin(clock.nowUs);
    try {
      // A leg can report `disconnected` while its socket is still open (the
      // half-open case the liveness probe catches). Close it before dialling
      // BLE so it cannot keep carrying frames behind the new route. The
      // route must also stop naming it: the session is gone, and a stale
      // `tcpDeviceId` would later read as adoption and keep an abandoned
      // dial alive past its probe budget, making every following tick join
      // it instead of dialling fresh. The candidate stays in
      // `tcpCandidates`, so the ticks after the failover still retry it.
      final stalledTcpId = route.tcpDeviceId;
      route.tcpDeviceId = null;
      if (stalledTcpId != null) {
        try {
          await tcp.disconnect(stalledTcpId);
        } catch (_) {
          // A link that already dropped needs no further teardown.
        }
      }
      final tried = <String>{};
      var lastReason = 'no_candidate';

      final inFlightPrewarm = route.prewarmFuture;
      final inFlightBleId = route.prewarmBleId;
      if (inFlightPrewarm != null && inFlightBleId != null) {
        tried.add(inFlightBleId);
        lastReason = 'connect_threw';
        await inFlightPrewarm;
        if (_disposed || route.intentional) return;
        if (route.bleDeviceId == inFlightBleId) {
          lastReason = 'activation_threw';
          try {
            await _activateBle(route);
            final nowUs = clock.nowUs;
            route.timeline.onFailoverEnd(nowUs, candidates: tried.length);
            route.fastRetryUntilUs = nowUs + upgradeRetryWindow.inMicroseconds;
            return;
          } catch (_) {
            if (route.bleDeviceId == inFlightBleId) await _rejectBle(route);
          }
        }
      } else {
        final standbyBleId = route.bleDeviceId;
        if (standbyBleId != null) {
          try {
            final state = await ble.connectionState(standbyBleId).first;
            if (state == BleConnectionState.connected) {
              tried.add(standbyBleId);
              lastReason = 'activation_threw';
              await _activateBle(route);
              final nowUs = clock.nowUs;
              route.timeline.onFailoverEnd(nowUs, candidates: tried.length);
              route.fastRetryUntilUs =
                  nowUs + upgradeRetryWindow.inMicroseconds;
              return;
            }
            await _rejectBle(route);
          } catch (_) {
            if (route.bleDeviceId == standbyBleId) await _rejectBle(route);
          }
        }
      }

      Future<bool> tryCandidates(List<String> candidates) async {
        for (final bleId in candidates) {
          if (_disposed || route.intentional) return false;
          if (!tried.add(bleId)) continue;
          lastReason = 'connect_threw';
          final requireIdentity =
              route.bridgeId != null &&
              _ff16VerifiedBridgeIds[bleId] != route.bridgeId;
          try {
            await _connectBle(route, bleId, requireIdentity: requireIdentity);
            lastReason = 'activation_threw';
            await _activateBle(route);
            final nowUs = clock.nowUs;
            route.timeline.onFailoverEnd(nowUs, candidates: tried.length);
            // BLE carries now, so the fast retry window is open: a failed
            // upgrade dial retries within `upgradeRetryDelay` until this
            // closes, then the periodic tick paces the retries again.
            route.fastRetryUntilUs = nowUs + upgradeRetryWindow.inMicroseconds;
            return true;
          } catch (_) {
            if (route.bleDeviceId == bleId) await _rejectBle(route);
            // Try the next scanned bridge before giving up the session.
          }
        }
        return false;
      }

      var bleCandidates = _bleCandidatesFor(
        route,
        route.deviceId,
        allowDeviceId: false,
      );
      if (await tryCandidates(bleCandidates)) return;

      if (bleScanWait > Duration.zero && !_disposed && !route.intentional) {
        final waitStopwatch = Stopwatch()..start();
        while (!_disposed && !route.intentional) {
          final remaining = bleScanWait - waitStopwatch.elapsed;
          if (remaining <= Duration.zero) break;
          if (_scanning) {
            await _awaitBleScanHit(remaining);
          } else {
            await _boundedFallbackScan(route, remaining, tried);
          }
          if (_disposed || route.intentional) return;
          bleCandidates = _bleCandidatesFor(
            route,
            route.deviceId,
            allowDeviceId: false,
          );
          final untried = [
            for (final id in bleCandidates)
              if (!tried.contains(id)) id,
          ];
          if (untried.isEmpty) break;
          if (await tryCandidates(untried)) return;
        }
      }

      route.timeline.onFailoverLost(
        candidates: tried.length,
        reason: tried.isEmpty ? 'no_candidate' : lastReason,
      );
      await _lose(route);
    } finally {
      route.switching = false;
      _kickUpgrade(route);
      if (identical(route.switchingDone, switchingDone)) {
        route.switchingDone = null;
      }
      if (!switchingDone.isCompleted) switchingDone.complete();
      _kickFallback(route);
    }
  }

  /// Runs a failover that arrived while a switch held the route.
  ///
  /// A TCP loss can be reported between the dial succeeding and the switch
  /// naming TCP active (the transport's state stream yields the current state
  /// on subscribe). [_fallbackToBle] cannot take the route then, so the loss
  /// is remembered and retried once the switch releases it.
  void _kickFallback(_Route route) {
    if (!route.tcpLost || route.switching || route.upgrading || _disposed) {
      return;
    }
    if (route.active != _Lane.tcp) {
      route.tcpLost = false;
      return;
    }
    route.tcpLost = false;
    unawaited(_fallbackToBle(route));
  }

  Future<void> _recoverFromBleDrop(_Route route) async {
    if (_disposed || route.intentional || route.switching) return;
    route.switching = true;
    final switchingDone = route.switchingDone = Completer<void>();
    try {
      if (route.tcpCandidates.isNotEmpty) {
        final candidates = route.tcpCandidates.length;
        var outcome = 'connect_threw';
        try {
          // Recovering the dropped BLE link over TCP is a dial back to TCP:
          // it counts once and writes the same terminal outcome an upgrade
          // dial writes, so the row reports the switch that actually landed.
          route.timeline.onUpgradeDialStart(clock.nowUs);
          String? id;
          try {
            id = await _tryTcp(route, _orderedTcpCandidates(route));
          } finally {
            route.timeline.onUpgradeDialEnd(clock.nowUs);
          }
          if (id == null) {
            outcome = 'dial_skipped';
          } else {
            outcome = 'activation_threw';
            await _activateTcp(route, id);
            outcome = 'landed';
            return;
          }
        } catch (_) {
          // Both paths are down; report the loss below.
        } finally {
          route.timeline.onUpgradeOutcome(outcome, candidates: candidates);
        }
      }
      await _lose(route);
    } finally {
      route.switching = false;
      if (identical(route.switchingDone, switchingDone)) {
        route.switchingDone = null;
      }
      if (!switchingDone.isCompleted) switchingDone.complete();
      _kickFallback(route);
    }
  }

  Future<void> _lose(_Route route) async {
    _stopUpgrade(route);
    route.tcpLost = false;
    // The route is over, so it must stop naming a TCP candidate: a stale
    // `tcpDeviceId` would read as adoption in `_tryTcp`'s teardown guard on
    // the next connect's dial.
    route.tcpDeviceId = null;
    // A drop is reported from the BLE subscription's own listener; awaiting
    // that generator's cancel() there can park the loss until the next event.
    // The streams are done after a loss, so detach without waiting.
    final tcpSub = route.tcpStateSub;
    final bleSub = route.bleStateSub;
    route.tcpStateSub = null;
    route.bleStateSub = null;
    route.tcpStateId = null;
    route.bleStateId = null;
    unawaited(tcpSub?.cancel());
    unawaited(bleSub?.cancel());
    final channels = List<_Channel>.of(route.channels);
    for (final channel in channels) {
      await channel.dropBleDrain();
      await channel.detach();
    }
    route.active = null;
    if (!_disposed) _setState(route, BleConnectionState.disconnected);
  }

  Future<void> _attemptUpgrade(_Route route) async {
    if (_disposed || route.intentional || route.upgrading) return;
    // A failover or loss owns the route right now; it will kick again if
    // BLE is the lane it leaves active.
    if (route.switching) return;
    if (route.active != _Lane.ble) return;
    // The upgrade dial is disabled; BLE stays the lane.
    if (upgradeProbeBudget <= Duration.zero) return;
    if (route.tcpCandidates.isEmpty) {
      route.timeline.onUpgradeOutcome('no_candidate', candidates: 0);
      return;
    }
    // A bridge that refused our token is not redialled blindly: wait out the
    // back-off, and stop once the cap says the token is simply wrong.
    if (route.tokenMismatch) return;
    final backoffUntil = route.authBackoffUntilUs;
    if (backoffUntil != null && clock.nowUs < backoffUntil) return;
    final identityBackoffUntil = route.identityBackoffUntilUs;
    if (identityBackoffUntil != null && clock.nowUs < identityBackoffUntil) {
      return;
    }
    route.upgrading = true;
    final candidates = route.tcpCandidates.length;
    var landed = false;
    var outcome = 'connect_threw';
    try {
      route.timeline.onUpgradeDialStart(clock.nowUs);
      // BLE carries the route while the dial runs, so fail fast: the
      // pass is cut at the upgrade budget — never above the probe
      // budget — and a failure re-arms below instead of holding the
      // leg's radio for a whole [tcpProbeBudget].
      var dialBudget = upgradeProbeBudget;
      if (tcpProbeBudget < dialBudget) dialBudget = tcpProbeBudget;
      String? id;
      try {
        id = await _tryTcp(
          route,
          _orderedTcpCandidates(route),
          budget: dialBudget,
        );
      } finally {
        route.timeline.onUpgradeDialEnd(clock.nowUs);
      }
      if (id == null) {
        outcome = 'dial_skipped';
        return;
      }
      // A drop, failover or connect may own the route right now, and it can
      // adopt this same socket (the transport hands out in-flight dials to
      // every joiner). Decide only once that switch has released the route:
      // whoever adopted the socket keeps it, and nobody else may close it.
      await _awaitSwitchRelease(route);
      if (route.switching) {
        // That switch published no completion, so the route is still not
        // settled: it may adopt this dial, and the probe must not close it.
        outcome = 'route_moved';
        return;
      }
      if (_disposed || route.intentional || route.active != _Lane.ble) {
        // The route moved on while this probe was dialling.
        outcome = 'route_moved';
        await _discardTcpProbe(route, id);
        return;
      }
      outcome = 'activation_threw';
      await _activateTcp(route, id);
      outcome = 'landed';
      landed = true;
      route.resetAuthBackoff();
      route.resetIdentityBackoff();
    } on WmrWsAuthException catch (error) {
      switch (error.failure) {
        case WmrWsAuthFailure.timeout:
          break;
        case WmrWsAuthFailure.unverifiedBridge:
        case WmrWsAuthFailure.serverProofInvalid:
          outcome = 'identity_failed';
          _onUpgradeIdentityFailed(route);
        case WmrWsAuthFailure.rejected:
        case WmrWsAuthFailure.noToken:
          outcome = 'auth_failed';
          await _onUpgradeAuthRefused(
            route,
            usedChallenge: error.usedChallenge,
          );
      }
    } catch (_) {
      // Stay on BLE; the re-arm below paces the next attempt.
    } finally {
      route.upgrading = false;
      route.timeline.onUpgradeOutcome(outcome, candidates: candidates);
      // A dial can report its loss while this probe is activating it: the
      // state stream yields on subscribe, before the switch names TCP active,
      // so the listener only remembers it. No other switch will release the
      // route, so retry it here.
      _kickFallback(route);
      if (!landed) _armFastRetry(route);
    }
  }

  /// Re-arms the next upgrade attempt at the fast [upgradeRetryDelay]
  /// cadence while the post-failover window is open, so a failed dial does
  /// not wait a whole [upgradeInterval] tick before the bridge's port is
  /// tried again.
  ///
  /// One re-arm is pending at a time and none is armed while a dial is in
  /// flight or a switch holds the route, so the fast cadence never adds a
  /// second dial to the one already running. A non-positive
  /// [upgradeInterval] disables the automatic upgrade, so a kicked dial
  /// chains no re-arm either.
  void _armFastRetry(_Route route) {
    if (_disposed || route.intentional || route.upgrading || route.switching) {
      return;
    }
    if (route.active != _Lane.ble) return;
    if (route.authFailures > 0 || route.identityFailures > 0) return;
    if (upgradeInterval <= Duration.zero) return;
    if (upgradeRetryDelay <= Duration.zero) return;
    final until = route.fastRetryUntilUs;
    if (until == null || clock.nowUs >= until) return;
    route.fastRetryTimer ??= Timer(upgradeRetryDelay, () {
      route.fastRetryTimer = null;
      unawaited(_attemptUpgrade(route));
    });
  }

  /// Waits until no switch holds the route. A switch that started while a
  /// probe was dialling may adopt the probe's socket, so the probe must not
  /// judge it until that switch has finished.
  Future<void> _awaitSwitchRelease(_Route route) async {
    while (route.switching && !_disposed) {
      final done = route.switchingDone;
      if (done == null) return;
      await done.future;
    }
  }

  Future<void> _discardTcpProbe(_Route route, String id) async {
    // A switch owns the route right now and may still adopt this dial, so the
    // socket is not the probe's to close.
    if (route.switching) return;
    // Never close the socket the route is actively using over TCP. A TCP
    // route on a different candidate does not own this probe's socket, so
    // the probe must still be closed.
    if (route.active == _Lane.tcp && route.tcpDeviceId == id) return;
    // A newer probe or recovery dial owns this candidate; closing it here
    // would tear down the dial that joiner is about to adopt.
    if (route.tcpDials.containsKey(id)) return;
    if (route.tcpDeviceId == id) route.tcpDeviceId = null;
    try {
      await tcp.disconnect(id);
    } catch (_) {
      // The probe socket may already be gone.
    }
  }

  void _startUpgrade(_Route route) {
    if (_disposed ||
        upgradeInterval <= Duration.zero ||
        route.tcpCandidates.isEmpty) {
      return;
    }
    route.upgradeTimer ??= Timer.periodic(upgradeInterval, (_) {
      unawaited(_attemptUpgrade(route));
    });
  }

  void _stopUpgrade(_Route route) {
    route.upgradeTimer?.cancel();
    route.upgradeTimer = null;
    route.fastRetryTimer?.cancel();
    route.fastRetryTimer = null;
  }

  Future<_LanEndpoint?> _readBleEndpoint(String bleId, {_Route? route}) async {
    try {
      final value = await ble.read(
        bleId,
        wmrBridgeServiceUuid,
        wmrBridgeVersionCharUuid,
      );
      final endpoint = _LanEndpoint.parse(value);
      if (endpoint != null && endpoint.bridgeId.isNotEmpty) {
        final changed = _ff16VerifiedBridgeIds[bleId] != endpoint.bridgeId;
        _ff16VerifiedBridgeIds[bleId] = endpoint.bridgeId;
        if (changed && route != null) {
          _notifyReadiness(route.deviceId);
        }
      }
      return endpoint;
    } catch (_) {
      // FF16 is a plain version string on older bridges, not this document.
      return null;
    }
  }

  Future<void> _learnBleEndpoint(_Route route, _LanEndpoint endpoint) async {
    final bleId = route.bleDeviceId;
    if (bleId == null) return;
    _rememberBridge(route, endpoint.bridgeId);

    route.resetAuthBackoff();
    route.learnedEndpoint = endpoint;
    String? token;
    if (endpoint.authRequired) {
      token = await _readBleToken(bleId);
      if (token == null) return;
      route.lastToken = token;
      final learned = onTokenLearned;
      if (learned != null && endpoint.bridgeId.trim().isNotEmpty) {
        try {
          learned(endpoint.bridgeId, endpoint.hosts, endpoint.port, token);
        } catch (_) {
          // Saving the token is best-effort; the dial still proceeds.
        }
      }
    }
    _registerLanCandidates(route, endpoint, token);
    // The link is about to become active on BLE; retry TCP as soon as it does
    // rather than waiting for the first periodic tick.
    route.upgradeNow = true;
    _startUpgrade(route);
  }

  void _registerLanCandidates(
    _Route route,
    _LanEndpoint endpoint,
    String? token,
  ) {
    for (final host in endpoint.hosts) {
      final candidate = WmrWsEndpoint(
        host: host,
        port: endpoint.port,
        path: endpoint.path,
        name: endpoint.name,
        bridgeId: endpoint.bridgeId,
        token: token,
      );
      tcp.registerEndpoint(candidate);
      route.tcpCandidates.add(candidate.resolvedDeviceId);
    }
  }

  /// A Wi-Fi upgrade dial failed bridge identity verification
  /// (`unverifiedBridge` or `serverProofInvalid`). Back off using the
  /// dedicated identity counter without ever invalidating the saved token or
  /// raising a token-mismatch prompt.
  void _onUpgradeIdentityFailed(_Route route) {
    route.identityFailures++;
    var waitUs = authRetryBackoff.inMicroseconds;
    final maxUs = authRetryBackoffMax.inMicroseconds;
    if (waitUs > 0 && maxUs > 0) {
      for (var i = 1; i < route.identityFailures && waitUs < maxUs; i++) {
        waitUs *= 2;
      }
      if (waitUs > maxUs) waitUs = maxUs;
      route.identityBackoffUntilUs = clock.nowUs + waitUs;
    }
  }

  /// A Wi-Fi upgrade dial was refused with `auth_failed` / 4401. In a legacy
  /// token exchange, drop the cached token; in a challenge exchange, keep the
  /// saved token intact (rate limiting or a look-alike can also return
  /// `auth_failed`). Re-read FF13 over encrypted BLE (the link is on BLE
  /// here) and replace the token only when FF13 supplies a different one;
  /// otherwise back off exponentially and, past [authMaxAttempts], flag a
  /// token mismatch.
  Future<void> _onUpgradeAuthRefused(
    _Route route, {
    required bool usedChallenge,
  }) async {
    route.authFailures++;
    final bridgeId = route.bridgeId ?? route.learnedEndpoint?.bridgeId;
    if (!usedChallenge && bridgeId != null && bridgeId.isNotEmpty) {
      try {
        onTokenInvalidated?.call(
          bridgeId,
          route.learnedEndpoint?.hosts ?? const <String>[],
        );
      } catch (_) {}
    }
    final endpoint = route.learnedEndpoint;
    final bleId = route.bleDeviceId;
    if (endpoint != null && bleId != null && route.active == _Lane.ble) {
      final fresh = await _readBleToken(bleId);
      if (fresh != null && fresh != route.lastToken) {
        route.lastToken = fresh;
        _registerLanCandidates(route, endpoint, fresh);
        final learned = onTokenLearned;
        if (learned != null && endpoint.bridgeId.trim().isNotEmpty) {
          try {
            learned(endpoint.bridgeId, endpoint.hosts, endpoint.port, fresh);
          } catch (_) {}
        }
        if (route.authFailures < authMaxAttempts) {
          route.authBackoffUntilUs = null;
          return;
        }
      }
    }
    if (route.authFailures >= authMaxAttempts) {
      route.tokenMismatch = true;
      if (bridgeId != null && bridgeId.isNotEmpty) {
        try {
          onTokenMismatch?.call(bridgeId);
        } catch (_) {}
      }
      return;
    }
    var wait = authRetryBackoff * (1 << (route.authFailures - 1));
    if (wait > authRetryBackoffMax) wait = authRetryBackoffMax;
    route.authBackoffUntilUs = clock.nowUs + wait.inMicroseconds;
  }

  void _notifyUnverifiedBridge(
    WmrWsAuthException error,
    _Route route,
    String deviceId,
  ) {
    final callback = onUnverifiedBridge;
    if (callback == null) return;
    final endpoint = tcp.endpointFor(deviceId);
    final host = error.host ?? endpoint?.host;
    if (host == null || host.isEmpty) return;
    final port = error.port ?? endpoint?.port ?? wmrWsDefaultPort;
    final rawBridgeId = error.bridgeId ?? route.bridgeId ?? endpoint?.bridgeId;
    final bridgeId = rawBridgeId != null && rawBridgeId.isNotEmpty
        ? rawBridgeId
        : null;
    try {
      callback(
        UnverifiedBridgeRefusal(host: host, port: port, bridgeId: bridgeId),
      );
    } catch (_) {}
  }

  static int _tcpErrorPriority(Object error) {
    if (error is WmrWsAuthException) {
      if (error.isIdentityFailure) return 3;
      if (error.failure != WmrWsAuthFailure.timeout) return 2;
      return 0;
    }
    if (error is WmrWsHandshakeException) return 1;
    return 0;
  }

  static bool _shouldReplaceTcpError(Object? current, Object next) {
    if (current == null) return true;
    final currentPriority = _tcpErrorPriority(current);
    final nextPriority = _tcpErrorPriority(next);
    if (nextPriority > currentPriority) return true;
    if (nextPriority < currentPriority) return false;
    return currentPriority == 0;
  }

  Future<String?> _readBleToken(String bleId) async {
    try {
      final value = await ble.read(
        bleId,
        wmrBridgeServiceUuid,
        wmrBridgeConfigCharUuid,
      );
      final decoded = jsonDecode(utf8.decode(value));
      if (decoded is Map && decoded['type'] == 'wmr_ble_session') {
        final token = decoded['token'];
        if (token is String && token.isNotEmpty) return token;
      }
    } catch (_) {
      // FF13 may be absent, or still hold a calibration window.
    }
    return null;
  }

  void _rememberBridge(_Route route, String? bridgeId) {
    if (bridgeId == null || bridgeId.isEmpty) return;
    final known = route.bridgeId;
    if (known != null && known != bridgeId) return;
    final changed = known != bridgeId;
    route.bridgeId = bridgeId;
    _bridgeIds[route.deviceId] = bridgeId;
    final tcpId = route.tcpDeviceId;
    if (tcpId != null) _bridgeIds[tcpId] = bridgeId;
    final bleId = route.bleDeviceId;
    if (bleId != null) _bridgeIds[bleId] = bridgeId;
    if (changed) {
      _notifyReadiness(route.deviceId);
      _maybePrewarmBle(route);
    }
  }

  /// Starts a bounded [ble.scan] when `_fallbackToBle` has zero untried
  /// candidates and no scan is currently running, waiting up to [timeout] for
  /// a new hit or clean cancellation on disconnect/disposal.
  Future<void> _boundedFallbackScan(
    _Route route,
    Duration timeout,
    Set<String> tried,
  ) async {
    if (_disposed || route.intentional || timeout <= Duration.zero) return;
    final done = Completer<void>();
    Timer? timer;
    StreamSubscription<BleScanResult>? sub;
    var scanFailed = false;

    void finish() {
      timer?.cancel();
      timer = null;
      if (!done.isCompleted) done.complete();
    }

    route.fallbackScanCancel = finish;
    timer = Timer(timeout, finish);
    try {
      sub = ble.scan().listen(
        (result) {
          _scanHits[result.deviceId] = _ScanHit(result, fromBle: true);
          _notifyReadiness(route.deviceId);
          if (!tried.contains(result.deviceId) &&
              !_claimedByOtherRoute(result.deviceId, route)) {
            finish();
          }
        },
        onError: (Object _) {
          scanFailed = true;
          finish();
        },
        onDone: finish,
      );
    } catch (_) {
      scanFailed = true;
      finish();
    }

    try {
      await done.future;
    } finally {
      timer?.cancel();
      if (identical(route.fallbackScanCancel, finish)) {
        route.fallbackScanCancel = null;
      }
      unawaited(sub?.cancel());
      if (!scanFailed && !_scanning && !_disposed) {
        try {
          await ble.stopScan();
        } catch (_) {}
      }
    }
  }

  String? _bridgeIdForDevice(String deviceId) =>
      _bridgeIds[deviceId] ?? _routes[deviceId]?.bridgeId;

  /// Wakes [connect] waiters: a BLE hit arrived or the scan stopped.
  void _wakeScanWaiters() {
    final wake = _scanWake;
    _scanWake = null;
    if (wake != null && !wake.isCompleted) wake.complete();
  }

  Future<void> _awaitBleScanHit(Duration timeout) async {
    final wake = _scanWake ??= Completer<void>();
    try {
      await wake.future.timeout(timeout);
    } on TimeoutException {
      // No BLE bridge advertised in time; the caller reports the TCP error.
    } finally {
      if (identical(_scanWake, wake)) _scanWake = null;
    }
  }

  void _setState(_Route route, BleConnectionState state) {
    if (route.state == state) return;
    route.state = state;
    if (!route.states.isClosed) route.states.add(state);
  }
}

enum _Lane { tcp, ble }

class _Route {
  _Route(
    this.deviceId,
    this.tcp,
    this.ble,
    this.clock, {
    void Function()? onFirstTcpRecord,
    this.notifyUnsupported,
  }) : timeline = LinkTimelineRecorder(onFirstTcpRecord: onFirstTcpRecord);

  final void Function(String deviceId, String characteristicUuid)?
  notifyUnsupported;

  final String deviceId;
  final WmrWsTransport tcp;
  final BleTransport ble;
  final MonotonicClock clock;
  // Closed in _Route.dispose() via route teardown.
  // ignore: close_sinks
  final StreamController<BleConnectionState> states =
      StreamController.broadcast();
  final List<_Channel> channels = [];
  final Map<String, int> bleRefs = {};

  /// Recovery-path marks of this route's link switches: the most recent
  /// episode, plus the last finished episodes before it.
  final LinkTimelineRecorder timeline;

  String? bridgeId;
  String? bleDeviceId;
  String? lastBleDeviceId;
  String? tcpDeviceId;
  String? lastWorkingTcpDeviceId;
  final Set<String> tcpCandidates = {};

  Future<void>? prewarmFuture;
  String? prewarmBleId;
  bool prewarmCancelled = false;
  final Set<String> mismatchedBleIds = {};
  final Set<String> failedPrewarmBleIds = {};
  _LanEndpoint? pendingBleEndpoint;

  /// The dial attempt that currently owns each TCP candidate, so a probe that
  /// timed out can tell whether its connection was adopted or replaced.
  final Map<String, int> tcpDials = {};
  int tcpDialSeq = 0;
  _Lane? active;
  BleConnectionState state = BleConnectionState.disconnected;
  bool intentional = false;
  bool switching = false;
  bool upgrading = false;

  /// The watched TCP leg's last reported state: true once it reported
  /// `disconnected`. A loss that lands while a switch still holds the route
  /// is remembered here and retried by [_kickFallback].
  bool tcpLost = false;

  /// Completed when an in-flight failover or loss finishes, so a concurrent
  /// [CompositeBleTransport.connect] can wait instead of returning as if the
  /// route were already dialled.
  Completer<void>? switchingDone;

  /// Set when an FF16 endpoint document supplied LAN hosts during this BLE
  /// dial; [_activateBle] then probes TCP without waiting for a timer tick.
  bool upgradeNow = false;
  // Cancelled in _Route.dispose() / _detachTcp() / _detachBle().
  // ignore: cancel_subscriptions
  StreamSubscription<BleConnectionState>? tcpStateSub;
  // Cancelled in _Route.dispose() / _detachTcp() / _detachBle().
  // ignore: cancel_subscriptions
  StreamSubscription<BleConnectionState>? bleStateSub;
  String? tcpStateId;
  String? bleStateId;
  Timer? upgradeTimer;

  /// Consecutive Wi-Fi dials refused with `auth_failed` / 4401, and the
  /// back-off state they drive. See [CompositeBleTransport.authMaxAttempts].
  int authFailures = 0;
  int? authBackoffUntilUs;
  bool tokenMismatch = false;
  String? lastToken;
  _LanEndpoint? learnedEndpoint;

  /// Consecutive Wi-Fi dials that failed bridge identity verification
  /// (`unverifiedBridge` or `serverProofInvalid`), and the back-off deadline
  /// they drive. Never triggers [tokenMismatch]; reset by a proven connect.
  int identityFailures = 0;
  int? identityBackoffUntilUs;

  void resetAuthBackoff() {
    authFailures = 0;
    authBackoffUntilUs = null;
    tokenMismatch = false;
  }

  void resetIdentityBackoff() {
    identityFailures = 0;
    identityBackoffUntilUs = null;
  }

  /// The pending fast re-arm of the next upgrade attempt, armed when a dial
  /// fails inside the post-failover window. One at a time; [_stopUpgrade]
  /// cancels it with the periodic tick.
  Timer? fastRetryTimer;

  /// When the post-failover fast retry window closes, microseconds on
  /// [clock]; null before this route's first failover. A later failover
  /// moves the anchor with it.
  int? fastRetryUntilUs;

  /// Monotonic generation of BLE notification attachments. Incremented when a
  /// channel attaches on [_Lane.ble], so a decoupled [_disableBleNotifications]
  /// from an earlier TCP switch stops instead of turning off newly
  /// re-attached CCCDs.
  int bleTeardownEpoch = 0;

  void cancelFallbackScan() {
    final cancel = fallbackScanCancel;
    fallbackScanCancel = null;
    cancel?.call();
  }

  /// Active cancellation callback for an in-flight bounded failover scan.
  void Function()? fallbackScanCancel;

  /// Active cancellation callbacks for in-flight [_disableBleNotifications]
  /// calls on this route, so teardown/suspend/dispose can cancel their timers
  /// immediately without waiting for the bound.
  final Set<void Function()> bleTeardownCancels = {};

  void cancelBleTeardowns() {
    for (final cancel in bleTeardownCancels.toList()) {
      cancel();
    }
    bleTeardownCancels.clear();
  }

  void cancelEchoDrain() {
    echoRequestsInFlight = 0;
    final done = echoDrained;
    echoDrained = null;
    if (done != null && !done.isCompleted) done.complete();
  }

  /// FF15 pings written on BLE whose answer has not arrived yet.
  int echoRequestsInFlight = 0;

  /// Completed when [echoRequestsInFlight] reaches zero, so the drain that
  /// follows a BLE-to-TCP switch can cancel the BLE subscription at the right
  /// moment instead of dropping the answer.
  Completer<void>? echoDrained;

  void echoRequestSent() {
    echoRequestsInFlight++;
    echoDrained ??= Completer<void>();
  }

  void echoAnswerReceived() {
    if (echoRequestsInFlight > 0) echoRequestsInFlight--;
    if (echoRequestsInFlight > 0) return;
    final done = echoDrained;
    echoDrained = null;
    if (done != null && !done.isCompleted) done.complete();
  }

  /// Waits for the answers to pings already written on BLE, bounded by
  /// [timeout] so a bridge that never answers cannot pin the CCCD on forever.
  Future<void> waitForEchoDrain(Duration timeout) async {
    if (echoRequestsInFlight == 0) return;
    final done = echoDrained ??= Completer<void>();
    final timer = Timer(timeout, () {
      if (!done.isCompleted) done.complete();
    });
    await done.future;
    timer.cancel();
    echoRequestsInFlight = 0;
    if (identical(echoDrained, done)) echoDrained = null;
  }

  BleTransport? transportFor(_Lane? lane) => switch (lane) {
    _Lane.tcp => tcp,
    _Lane.ble => ble,
    null => null,
  };

  String? deviceIdFor(_Lane? lane) => switch (lane) {
    _Lane.tcp => tcpDeviceId,
    _Lane.ble => bleDeviceId,
    null => null,
  };

  void addBleRef(String serviceUuid, String characteristicUuid) {
    final key = '$serviceUuid|$characteristicUuid';
    bleRefs[key] = (bleRefs[key] ?? 0) + 1;
  }

  void removeBleRef(String serviceUuid, String characteristicUuid) {
    final key = '$serviceUuid|$characteristicUuid';
    final remaining = (bleRefs[key] ?? 0) - 1;
    if (remaining <= 0) {
      bleRefs.remove(key);
    } else {
      bleRefs[key] = remaining;
    }
  }
}

class _Channel {
  _Channel(this.route, this.serviceUuid, this.characteristicUuid);

  final _Route route;
  final String serviceUuid;
  final String characteristicUuid;
  StreamSubscription<BleNotification>? _subscription;
  _Lane? _subscriptionLane;

  /// The BLE subscriptions kept open across a switch to TCP until the FF15
  /// answers already in flight have landed. One per handoff: a route that goes
  /// back to BLE and leaves again gets a second entry instead of overwriting
  /// the first.
  final Set<StreamSubscription<BleNotification>> _bleDrains = {};

  late final StreamController<BleNotification> _controller =
      StreamController<BleNotification>.broadcast(
        onListen: attach,
        onCancel: () {
          route.channels.remove(this);
          unawaited(detach());
        },
      );

  Stream<BleNotification> get stream => _controller.stream;

  bool get isLive => _controller.hasListener && !_controller.isClosed;

  /// The FF15 echo characteristic, whose replies may land after a switch.
  bool get isEcho => characteristicUuid == wmrBridgeEchoCharUuid;

  /// Generation of the latest BLE subscription. A handed-off BLE listener can
  /// still be alive when the route re-attaches on BLE, and both would receive
  /// the same broadcast; only the newest forwards and counts an answer.
  int _bleListenerSeq = 0;

  /// The key used by [_Route.bleRefs] for this channel's CCCD.
  String get refKey => '$serviceUuid|$characteristicUuid';

  void attach() {
    if (_subscription != null) return;
    final lane = route.active;
    final transport = route.transportFor(lane);
    final deviceId = route.deviceIdFor(lane);
    if (lane == null || transport == null || deviceId == null) return;
    final seq = lane == _Lane.ble ? ++_bleListenerSeq : 0;
    try {
      late final StreamSubscription<BleNotification> subscription;
      subscription = transport
          .subscribe(deviceId, serviceUuid, characteristicUuid)
          .listen(
            (notification) {
              // A kept drain may still be listening next to the BLE
              // subscription that replaced it. Forward and count the answer
              // once, from the newest BLE listener only. Also drop any late
              // notification on a superseded/detached BLE subscription.
              if (lane == _Lane.ble) {
                if (seq != _bleListenerSeq) return;
                final isActive = identical(_subscription, subscription);
                final isDrain = _bleDrains.contains(subscription);
                if (!isActive && !isDrain) return;
                if (!isDrain && route.active != _Lane.ble) return;
              }
              // Only a BLE-lane answer proves the kept BLE subscription has
              // drained; a TCP answer must not cancel it early.
              if (isEcho && lane == _Lane.ble) route.echoAnswerReceived();
              // The timeline records the arrival on the lane that carried
              // it: the TCP stamp is the transport's own, a BLE record is
              // re-stamped below like the notification itself.
              if (lane == _Lane.ble) {
                if (route.active == _Lane.ble) {
                  route.timeline.onBleRecord(route.clock.nowUs);
                }
              } else {
                // The wall anchor is the receipt instant, not the moment this
                // listener runs: back-date it by the delivery delay on the
                // same clock that stamped the record.
                final receivedAtUs = notification.receivedAtUs;
                route.timeline.onTcpRecord(
                  receivedAtUs,
                  wallUs:
                      DateTime.now().microsecondsSinceEpoch -
                      (route.clock.nowUs - receivedAtUs),
                  session: route.tcpDeviceId,
                );
              }
              if (_controller.isClosed) return;
              _controller.add(
                lane == _Lane.ble
                    ? BleNotification(
                        value: notification.value,
                        receivedAtUs: route.clock.nowUs,
                      )
                    : notification,
              );
            },
            onError: (Object error, StackTrace stackTrace) {
              if (_isNotSupported(error)) {
                _reportUnsupported(deviceId);
                return;
              }
              if (!_controller.isClosed) {
                _controller.addError(error, stackTrace);
              }
            },
          );
      _subscription = subscription;
      _subscriptionLane = lane;
      if (lane == _Lane.ble) {
        route.bleTeardownEpoch++;
        route.addBleRef(serviceUuid, characteristicUuid);
      }
    } catch (error, stackTrace) {
      if (_isNotSupported(error)) {
        _reportUnsupported(deviceId);
        return;
      }
      if (!_controller.isClosed) _controller.addError(error, stackTrace);
    }
  }

  static bool _isNotSupported(Object error) =>
      error.toString().contains('org.bluez.Error.NotSupported');

  /// A provisioning-only Pi refuses StartNotify on FF11/FF12/FF14. That is a
  /// capability, not a fault: report it once and leave the channel idle.
  void _reportUnsupported(String deviceId) {
    try {
      route.notifyUnsupported?.call(deviceId, characteristicUuid);
    } catch (_) {}
  }

  Future<void> detach() async {
    final subscription = _subscription;
    final lane = _subscriptionLane;
    _subscription = null;
    _subscriptionLane = null;
    if (subscription != null && lane == _Lane.ble) {
      _bleListenerSeq++;
      route.removeBleRef(serviceUuid, characteristicUuid);
    }
    await subscription?.cancel();
  }

  /// Moves the live BLE subscription out of the active slot so [attach] can
  /// subscribe on the new lane while the old link stays open. The caller owns
  /// the returned subscription and passes it to [drainBle].
  StreamSubscription<BleNotification>? handOffBleToDrain() {
    final subscription = _subscription;
    if (subscription == null) return null;
    _subscription = null;
    _subscriptionLane = null;
    _bleDrains.add(subscription);
    return subscription;
  }

  /// Cancels one handed-off BLE subscription once its echo answers have
  /// drained, then releases the CCCD that was kept on for it.
  Future<void> drainBle(
    _Route route,
    StreamSubscription<BleNotification> subscription,
    Duration timeout,
  ) async {
    var owned = false;
    try {
      await route.waitForEchoDrain(timeout);
    } finally {
      // Claim and cancel only this handoff: a second handoff owns its own
      // subscription and must survive this drain finishing. A drop or a
      // suspend has already removed every pending drain; those subscriptions
      // and their refs are not ours to release.
      owned = _bleDrains.remove(subscription);
      if (owned) {
        await subscription.cancel();
        route.removeBleRef(serviceUuid, characteristicUuid);
      }
    }
    if (!owned) return;
    // A fast switch back to BLE may have re-attached this channel on the same
    // CCCD, and another handoff may still be draining: either still needs the
    // CCCD on.
    if (_subscriptionLane == _Lane.ble || _bleDrains.isNotEmpty) return;
    final bleId = route.bleDeviceId;
    if (bleId == null) return;
    try {
      await route.ble.unsubscribe(bleId, serviceUuid, characteristicUuid);
    } catch (_) {
      // The link may already be gone; its CCC went with it.
    }
  }

  /// Cancels handed-off BLE subscriptions without the CCCD handshake; the
  /// link that carried them is gone, and each one releases the ref it kept.
  Future<void> dropBleDrain() async {
    final drains = _bleDrains.toList();
    _bleDrains.clear();
    for (final drain in drains) {
      await drain.cancel();
      route.removeBleRef(serviceUuid, characteristicUuid);
    }
  }

  Future<void> close() async {
    await dropBleDrain();
    await detach();
    if (!_controller.isClosed) await _controller.close();
  }
}

class _ScanHit {
  const _ScanHit(this.result, {required this.fromBle});

  final BleScanResult result;
  final bool fromBle;
}

class _LanEndpoint {
  const _LanEndpoint({
    required this.bridgeId,
    required this.hosts,
    required this.port,
    required this.path,
    this.name,
    this.authRequired = false,
  });

  final String bridgeId;
  final List<String> hosts;
  final int port;
  final String path;
  final String? name;
  final bool authRequired;

  static _LanEndpoint? parse(Uint8List value) {
    try {
      final decoded = jsonDecode(utf8.decode(value));
      if (decoded is! Map) return null;
      if (decoded['type'] != 'wmr_ble_endpoint') return null;
      final bridgeId = decoded['bridge_id'];
      final port = decoded['port'];
      final hostsValue = decoded['hosts'];
      if (bridgeId is! String || bridgeId.isEmpty) return null;
      if (port is! int || port < 1 || port > 65535) return null;
      final hosts = <String>[];
      if (hostsValue is List) {
        for (final host in hostsValue) {
          if (host is String && host.trim().isNotEmpty) hosts.add(host);
        }
      }
      if (hosts.isEmpty) return null;
      final pathValue = decoded['path'];
      final name = decoded['name'];
      return _LanEndpoint(
        bridgeId: bridgeId,
        hosts: List.unmodifiable(hosts),
        port: port,
        path: pathValue is String && pathValue.startsWith('/')
            ? pathValue
            : wmrWsDefaultPath,
        name: name is String && name.isNotEmpty ? name : null,
        authRequired: decoded['authRequired'] == true,
      );
    } catch (_) {
      return null;
    }
  }
}
