import 'dart:async';
import 'dart:typed_data';

import 'package:wmr_core/ble/ble_transport.dart';
import 'package:wmr_core/ble/fake_wmr_bridge.dart';

import 'ble_adapter.dart';

/// Scriptable [BleAdapter] that records every call in order.
class FakeBleAdapter implements BleAdapter {
  final List<String> calls = [];

  bool permissionsGranted = true;
  bool grantOnRequest = true;
  BleAvailability availabilityState = BleAvailability.poweredOn;
  bool supportsPriority = true;
  int negotiatedMtu = 185;
  List<BleServiceInfo> services = fakeBridgeDevice.services;
  Object? connectError;

  /// Upcoming [connect] calls that fail with [connectError] (or a generic
  /// error when that is null). Lets a test make just the first automatic
  /// re-dial fail and check that the retry loop dials again.
  int connectFailureCount = 0;

  /// When set, [availability] waits for this completer before answering.
  Completer<void>? availabilityGate;

  /// When set, [connect] waits for this completer before answering.
  Completer<void>? connectGate;

  /// When set, [discoverServices] waits for this completer before answering.
  Completer<void>? discoveryGate;

  /// When set, [requestMtu] waits for this completer before answering.
  Completer<void>? mtuGate;

  /// When set, [read] waits for this completer before answering.
  Completer<void>? readGate;

  /// Object? set to make [requestMtu] throw.
  Object? mtuError;

  /// Object? set to make [discoverServices] throw.
  Object? discoveryError;

  /// Object? set to make [read] throw.
  Object? readError;

  /// Canned payloads returned by [read], keyed by lower-case characteristic UUID.
  final Map<String, Uint8List> readValues = {};

  /// Characteristic UUIDs passed to [read] in order.
  final List<String> readCharacteristics = [];

  /// Forwarded `timeout` arguments from [requestMtu], [discoverServices], and [read].
  final List<Duration?> mtuTimeouts = [];
  final List<Duration?> discoveryTimeouts = [];
  final List<Duration?> readTimeouts = [];

  Duration? get lastMtuTimeout => mtuTimeouts.isEmpty ? null : mtuTimeouts.last;
  Duration? get lastDiscoveryTimeout =>
      discoveryTimeouts.isEmpty ? null : discoveryTimeouts.last;
  Duration? get lastReadTimeout =>
      readTimeouts.isEmpty ? null : readTimeouts.last;

  // Sync, like a platform callback: the transport must stamp in the callback.
  final _values = StreamController<(String?, String, Uint8List)>.broadcast(
    sync: true,
  );
  final _links = StreamController<AdapterConnectionEvent>.broadcast();
  final _scan = StreamController<BleScanResult>.broadcast();
  final _params = StreamController<AdapterConnectionParams>.broadcast();
  final _availability = StreamController<BleAvailability>.broadcast();

  void emitNotification(
    String characteristic,
    List<int> value, {
    String? deviceId,
  }) => _values.add((deviceId, characteristic, Uint8List.fromList(value)));

  void emitScanResult(BleScanResult r) => _scan.add(r);

  void emitParams(String deviceId, int intervalUs) => _params.add(
    AdapterConnectionParams(deviceId: deviceId, intervalUs: intervalUs),
  );

  /// Simulates the bridge dropping the link. With [deviceId] only that
  /// bridge's session sees the event; without it every session does (the
  /// single-bridge tests).
  void dropLink({String? deviceId}) {
    calls.add('link-dropped');
    _enabled.clear();
    _links.add(
      AdapterConnectionEvent(
        connected: false,
        error: 'gone',
        deviceId: deviceId,
      ),
    );
  }

  @override
  bool get supportsConnectionPriority => supportsPriority;

  @override
  Future<bool> hasPermissions() async => permissionsGranted;

  @override
  Future<void> requestPermissions() async {
    calls.add('requestPermissions');
    if (!grantOnRequest) throw StateError('denied by user');
    permissionsGranted = true;
  }

  /// Simulates the OS reporting a new radio state, as an adapter power cycle
  /// does: updates [availabilityState] and delivers the state on
  /// [availabilityChanges].
  void emitAvailability(BleAvailability state) {
    availabilityState = state;
    _availability.add(state);
  }

  @override
  Future<BleAvailability> availability() async {
    await availabilityGate?.future;
    return availabilityState;
  }

  @override
  Stream<BleAvailability> get availabilityChanges => _availability.stream;

  @override
  Stream<BleScanResult> get scanResults => _scan.stream;

  @override
  Future<void> startScan({
    required List<String> withServices,
    required List<String> withNamePrefixes,
  }) async => calls.add('startScan $withServices $withNamePrefixes');

  @override
  Future<void> stopScan() async => calls.add('stopScan');

  /// Devices the platform reports as already connected. They are returned by
  /// [systemDevices] instead of [scanResults], like a system-held HID link.
  List<BleScanResult> systemDeviceResults = [];

  /// When set, [systemDevices] throws it.
  Object? systemDevicesError;

  /// Each [systemDevices] call waits for the first completer here and returns
  /// its value, so a test can hold one enumeration open while a scan is
  /// cancelled or a new one starts.
  final List<Completer<List<BleScanResult>>> systemDevicesPending = [];

  @override
  Future<List<BleScanResult>> systemDevices({
    required List<String> withServices,
  }) async {
    calls.add('systemDevices $withServices');
    if (systemDevicesError != null) {
      Error.throwWithStackTrace(systemDevicesError!, StackTrace.current);
    }
    final pending = systemDevicesPending.isEmpty
        ? null
        : systemDevicesPending.removeAt(0);
    if (pending != null) return pending.future;
    return systemDeviceResults;
  }

  @override
  Future<void> connect(String deviceId) async {
    calls.add('connect');
    _enabled.clear();
    await connectGate?.future;
    if (connectFailureCount > 0) {
      connectFailureCount--;
      Error.throwWithStackTrace(
        connectError ?? StateError('connect failed'),
        StackTrace.current,
      );
    }
    if (connectError != null) {
      Error.throwWithStackTrace(connectError!, StackTrace.current);
    }
    _links.add(const AdapterConnectionEvent(connected: true));
  }

  @override
  Future<void> disconnect(String deviceId) async {
    calls.add('disconnect');
    _enabled.clear();
  }

  @override
  Stream<AdapterConnectionEvent> connectionEvents(String deviceId) =>
      _links.stream.where((e) => e.deviceId == null || e.deviceId == deviceId);

  @override
  Future<int> requestMtu(String deviceId, int mtu, {Duration? timeout}) async {
    calls.add('requestMtu $mtu');
    mtuTimeouts.add(timeout);
    await mtuGate?.future;
    if (mtuError != null) {
      Error.throwWithStackTrace(mtuError!, StackTrace.current);
    }
    calls.add('mtuResult $negotiatedMtu');
    return negotiatedMtu;
  }

  @override
  Future<void> requestHighConnectionPriority(String deviceId) async =>
      calls.add('priorityHigh');

  @override
  Future<List<BleServiceInfo>> discoverServices(
    String deviceId, {
    Duration? timeout,
  }) async {
    calls.add('discoverServices');
    discoveryTimeouts.add(timeout);
    final result = services;
    await discoveryGate?.future;
    if (discoveryError != null) {
      Error.throwWithStackTrace(discoveryError!, StackTrace.current);
    }
    return result;
  }

  /// Mirrors the firmware: while one of FF11/FF12/FF14 is enabled, enabling
  /// another fails with ATT error 0x80. State resets when the link drops or
  /// reconnects.
  bool bridgeExclusion = true;

  /// CCC writes in order, as `on <char>` / `off <char>`; `FAIL` entries mark
  /// refused writes.
  final List<String> ccc = [];
  final Set<String> _enabled = {};

  /// Characteristics whose enable or disable throws this.
  final Map<String, Object> enableErrors = {};
  final Map<String, Object> disableErrors = {};

  /// Upcoming [enableNotifications] calls refused with the platform's
  /// "write request busy" wording, as Android does when a CCCD write lands
  /// before the previous one landed.
  int enableBusyCount = 0;

  /// When set, [enableNotifications] waits for this before answering, so a
  /// test can hold the serial queue open.
  Completer<void>? enableGate;

  static String _short(String uuid) => uuid.substring(4, 8);
  static const _bridgeStreams = {'ff11', 'ff12', 'ff14'};

  @override
  Future<void> enableNotifications(
    String deviceId,
    String serviceUuid,
    String characteristicUuid,
  ) async {
    calls.add('enableNotifications');
    await enableGate?.future;
    final name = _short(characteristicUuid);
    if (enableBusyCount > 0) {
      // Android's "write request busy": the previous CCCD write had not
      // landed when this one was asked for.
      enableBusyCount--;
      ccc.add('BUSY on $name');
      throw const BleAdapterException(
        'failed to update descriptor write_Request_busy',
      );
    }
    final error = enableErrors[characteristicUuid];
    if (error != null) {
      ccc.add('FAIL on $name');
      Error.throwWithStackTrace(error, StackTrace.current);
    }
    if (bridgeExclusion &&
        _enabled.any((c) => c != name && _bridgeStreams.contains(c)) &&
        _bridgeStreams.contains(name)) {
      ccc.add('FAIL on $name');
      throw const BleAdapterException('other stream active', attError: 0x80);
    }
    _enabled.add(name);
    ccc.add('on $name');
  }

  @override
  Future<void> disableNotifications(
    String deviceId,
    String serviceUuid,
    String characteristicUuid,
  ) async {
    calls.add('disableNotifications');
    final error = disableErrors[characteristicUuid];
    if (error != null) {
      ccc.add('FAIL off ${_short(characteristicUuid)}');
      Error.throwWithStackTrace(error, StackTrace.current);
    }
    _enabled.remove(_short(characteristicUuid));
    ccc.add('off ${_short(characteristicUuid)}');
  }

  @override
  Stream<Uint8List> notifications(String deviceId, String characteristicUuid) =>
      _values.stream
          .where(
            (e) =>
                (e.$1 == null || e.$1 == deviceId) &&
                e.$2 == characteristicUuid,
          )
          .map((e) => e.$3);

  @override
  Future<Uint8List> read(
    String deviceId,
    String serviceUuid,
    String characteristicUuid, {
    Duration? timeout,
  }) async {
    calls.add('read');
    readCharacteristics.add(characteristicUuid);
    readTimeouts.add(timeout);
    await readGate?.future;
    if (readError != null) {
      Error.throwWithStackTrace(readError!, StackTrace.current);
    }
    return readValues[characteristicUuid.toLowerCase()] ?? Uint8List(16);
  }

  @override
  Future<void> write(
    String deviceId,
    String serviceUuid,
    String characteristicUuid,
    Uint8List value, {
    required bool withoutResponse,
  }) async => calls.add('write');

  @override
  Future<int> readRssi(String deviceId) async => -55;

  @override
  Stream<AdapterConnectionParams> get connectionParams => _params.stream;
}
