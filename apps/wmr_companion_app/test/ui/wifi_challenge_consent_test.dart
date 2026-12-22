import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wmr_ble/testing.dart';
import 'package:wmr_ble/wmr_ble.dart';
import 'package:wmr_companion/wmr_companion.dart'
    show CompositeBleTransport, CompositeLeg;
import 'package:wmr_companion_app/services/bridge_token_store.dart';
import 'package:wmr_companion_app/services/known_bridge_store.dart';
import 'package:wmr_companion_app/ui/connect/connect_providers.dart';
import 'package:wmr_companion_app/ui/connect/connect_screen.dart';
import 'package:wmr_companion_app/ui/debug/stream_settings.dart';
import 'package:wmr_core/ble/ble_transport.dart';
import 'package:wmr_core/ble/fake_wmr_bridge.dart';
import 'package:wmr_core/protocol/gatt.dart';
import 'package:wmr_ws/wmr_ws.dart';

import '../services/memory_secure_token_backend.dart';
import 'memory_known_bridge_store.dart';
import 'raw_mode_notifier.dart';

const _bridgeId = 'wmr-pi-0123456789';
const _token = 'k3J9-test-token-not-a-secret';

class _PassthroughHttpOverrides extends HttpOverrides {}

Future<WebSocket> _connectRealWs(String url) => Zone.root.run(
  () => HttpOverrides.runWithHttpOverrides(
    () => WebSocket.connect(url, protocols: const [wmrWsSubprotocol]),
    _PassthroughHttpOverrides(),
  ),
);

class _TestWsBridge {
  _TestWsBridge._(this._server, {required this.challengeReject});

  final HttpServer _server;
  final bool challengeReject;
  final List<WebSocket> _clients = [];
  final List<Map<String, Object?>> messages = [];
  final List<String> rawMessages = [];
  int connectCount = 0;

  int get port => _server.port;
  String get url => 'ws://127.0.0.1:$port/wmr';

  static Future<_TestWsBridge> start({bool challengeReject = false}) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final bridge = _TestWsBridge._(server, challengeReject: challengeReject);
    server.listen((request) async {
      final ws = await WebSocketTransformer.upgrade(
        request,
        protocolSelector: (protocols) =>
            protocols.contains(wmrWsSubprotocol) ? wmrWsSubprotocol : null,
      );
      bridge.connectCount++;
      bridge._clients.add(ws);
      ws.listen(
        (dynamic data) => bridge._onMessage(ws, data),
        onDone: () => bridge._clients.remove(ws),
        onError: (Object _) => bridge._clients.remove(ws),
      );
      ws.add(
        jsonEncode({
          'type': 'hello',
          'protocol': 1,
          'transport': 'wifi',
          'device': 'wmr-pi',
          'bridge_id': _bridgeId,
          'version': '0.3.0-test',
          'hostname': 'test-pi',
          'authRequired': true,
          'authMode': bridge.challengeReject ? 'challenge' : 'token',
          if (bridge.challengeReject) 'authNonce': generateWmrWsAuthNonce(),
          'streams': const ['raw', 'decoded', 'batched'],
          'recordSize': 56,
          'batchMax': 9,
          'fragmentCapacity': 244,
        }),
      );
    });
    return bridge;
  }

  void _send(WebSocket ws, Map<String, Object?> message) {
    if (ws.readyState != WebSocket.open) return;
    try {
      ws.add(jsonEncode(message));
      // ignore: avoid_catching_errors
    } on StateError {
      _clients.remove(ws);
    }
  }

  void _onMessage(WebSocket ws, dynamic data) {
    if (data is! String) return;
    rawMessages.add(data);
    final decoded = jsonDecode(data);
    if (decoded is! Map<String, Object?>) return;
    messages.add(decoded);
    switch (decoded['type']) {
      case 'auth':
        if (challengeReject) {
          _send(ws, {'type': 'error', 'code': 'auth_failed'});
          unawaited(ws.close(4401, 'auth_failed'));
        } else {
          _send(ws, {'type': 'auth_ok'});
        }
      case 'subscribe':
        _send(ws, {
          'type': 'subscribed',
          'stream': decoded['stream'],
          'recordSize': 56,
          'batchMax': 9,
          'fragmentCapacity': 244,
        });
      case 'unsubscribe':
        _send(ws, {'type': 'unsubscribed'});
      case 'ping':
        _send(ws, {
          'type': 'pong',
          'id': decoded['id'],
          't': decoded['t'],
          'serverTimeUs': 1000,
        });
      case 'close':
        unawaited(ws.close(1000, 'bye'));
    }
  }

  List<Map<String, Object?>> messagesOfType(String type) =>
      messages.where((m) => m['type'] == type).toList();

  Future<void> dropClients() async {
    for (final client in List<WebSocket>.of(_clients)) {
      await client.close(1001, 'dropped');
    }
  }

  Future<void> stop() async {
    await dropClients();
    await _server.close(force: true);
  }
}

class _BleEndpointAdapter extends FakeBleAdapter {
  _BleEndpointAdapter({required this.port, required this.host});

  final int port;
  final String host;

  @override
  Future<List<BleServiceInfo>> discoverServices(
    String deviceId, {
    Duration? timeout,
  }) async => fakeBridgeDeviceServices;

  @override
  Future<Uint8List> read(
    String deviceId,
    String serviceUuid,
    String characteristicUuid, {
    Duration? timeout,
  }) async {
    final c = characteristicUuid.toLowerCase();
    if (c == wmrBridgeVersionCharUuid) {
      return Uint8List.fromList(
        utf8.encode(
          jsonEncode({
            'type': 'wmr_ble_endpoint',
            'bridge_id': _bridgeId,
            'hosts': [host],
            'port': port,
            'path': '/wmr',
            'authRequired': true,
          }),
        ),
      );
    }
    if (c == wmrBridgeConfigCharUuid) {
      return Uint8List.fromList(
        utf8.encode(jsonEncode({'type': 'wmr_ble_session', 'token': _token})),
      );
    }
    return Uint8List(0);
  }
}

void main() {
  test('wifiFailureMessage covers unverifiedBridge and serverProofInvalid', () {
    final unverified = wifiFailureMessage(
      const WmrWsAuthException(
        WmrWsAuthFailure.unverifiedBridge,
        'cannot prove identity',
      ),
    );
    expect(unverified.toLowerCase(), contains('update'));
    expect(unverified, contains('Bluetooth'));

    final badProof = wifiFailureMessage(
      const WmrWsAuthException(
        WmrWsAuthFailure.serverProofInvalid,
        'invalid proof',
      ),
    );
    expect(badProof.toLowerCase(), contains('update'));
    expect(badProof, contains('Bluetooth'));
  });

  testWidgets(
    'auto-connect to a look-alike leaves saved token intact and shows no dialog',
    (tester) async {
      final server = (await tester.runAsync(_TestWsBridge.start))!;
      addTearDown(() => tester.runAsync(server.stop));

      final tokenBackend = MemorySecureTokenBackend();
      final tokenStore = BridgeTokenStore(tokenBackend);
      await tokenStore.save(
        bridgeId: _bridgeId,
        hosts: const ['192.0.2.10'],
        token: _token,
      );
      final knownStore = MemoryKnownBridgeStore();
      await knownStore.save(
        KnownBridge(
          bridgeId: _bridgeId,
          hosts: const ['192.0.2.10'],
          port: server.port,
          bleFallback: false,
        ),
      );

      tester.view.physicalSize = const Size(900, 1600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final ble = UniversalBleTransport(
        adapter: FakeBleAdapter(),
        scanTimeout: const Duration(minutes: 5),
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            realTransportProvider.overrideWithValue(ble),
            launchAutoConnectEnabledProvider.overrideWithValue(true),
            lanInterfaceProbeProvider.overrideWithValue(() async => true),
            lanDiscoveryProvider.overrideWithValue(
              () async => [
                WmrWsEndpoint(
                  host: '192.0.2.10',
                  port: server.port,
                  bridgeId: _bridgeId,
                ),
              ],
            ),
            knownBridgeStoreProvider.overrideWithValue(knownStore),
            bridgeTokenStoreProvider.overrideWithValue(tokenStore),
            wifiTransportFactoryProvider.overrideWithValue(
              (endpoint) => WmrWsTransport(
                endpoints: [endpoint],
                connector: (_) => _connectRealWs(server.url),
              ),
            ),
            streamModeProvider.overrideWith(RawModeNotifier.new),
          ],
          child: const MaterialApp(home: ConnectScreen()),
        ),
      );
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 250)),
      );
      await tester.pump();

      final container = ProviderScope.containerOf(
        tester.element(find.byType(ConnectScreen)),
      );
      final st = container.read(realDeviceProvider).status;
      expect(
        server.connectCount,
        greaterThanOrEqualTo(1),
        reason: 'phase=${st.phase} msg=${st.message}',
      );
      expect(server.messagesOfType('auth'), isEmpty);
      expect(server.rawMessages, everyElement(isNot(contains(_token))));
      expect(
        await tokenStore.load(bridgeId: _bridgeId, host: '192.0.2.10'),
        _token,
      );
      expect(
        find.byKey(const Key('legacy-bridge-consent-dialog')),
        findsNothing,
      );
      expect(container.read(realDeviceProvider).pendingLegacyConsent, isNull);

      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 6));
    },
  );

  testWidgets('dialog cancel sends nothing and Cancel is default', (
    tester,
  ) async {
    final server = (await tester.runAsync(_TestWsBridge.start))!;
    addTearDown(() => tester.runAsync(server.stop));

    tester.view.physicalSize = const Size(900, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final ble = UniversalBleTransport(
      adapter: FakeBleAdapter(),
      scanTimeout: const Duration(minutes: 5),
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          realTransportProvider.overrideWithValue(ble),
          launchAutoConnectEnabledProvider.overrideWithValue(false),
          lanInterfaceProbeProvider.overrideWithValue(() async => true),
          lanDiscoveryProvider.overrideWithValue(() async => const []),
          knownBridgeStoreProvider.overrideWithValue(MemoryKnownBridgeStore()),
          bridgeTokenStoreProvider.overrideWithValue(
            BridgeTokenStore(MemorySecureTokenBackend()),
          ),
          wifiTransportFactoryProvider.overrideWithValue(
            (endpoint) => WmrWsTransport(
              endpoints: [endpoint],
              connector: (_) => _connectRealWs(server.url),
            ),
          ),
          streamModeProvider.overrideWith(RawModeNotifier.new),
        ],
        child: const MaterialApp(home: ConnectScreen()),
      ),
    );
    await tester.pump();
    await tester.tap(find.text('Wi-Fi'));
    await tester.pump();

    await tester.enterText(find.byKey(const Key('wifi-host')), '192.0.2.10');
    await tester.enterText(
      find.byKey(const Key('wifi-port')),
      '${server.port}',
    );
    await tester.enterText(find.byKey(const Key('wifi-token')), _token);
    await tester.tap(find.byKey(const Key('wifi-ble-fallback')));
    await tester.pump();

    await tester.ensureVisible(find.text('Connect over Wi-Fi'));
    await tester.pump();
    await tester.tap(find.text('Connect over Wi-Fi'));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 200)),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(
      find.byKey(const Key('legacy-bridge-consent-dialog')),
      findsOneWidget,
    );
    expect(find.textContaining('older software'), findsOneWidget);
    expect(find.textContaining('unprotected'), findsOneWidget);
    expect(find.textContaining('Updating the bridge'), findsOneWidget);

    final cancelButton = tester.widget<FilledButton>(
      find.byKey(const Key('legacy-consent-cancel')),
    );
    expect(cancelButton.autofocus, isTrue);

    final container = ProviderScope.containerOf(
      tester.element(find.byType(ConnectScreen)),
    );
    // Cleared as soon as the dialog opened (one dialog per tap).
    expect(container.read(realDeviceProvider).pendingLegacyConsent, isNull);

    await tester.tap(find.byKey(const Key('legacy-consent-cancel')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.byKey(const Key('legacy-bridge-consent-dialog')), findsNothing);
    expect(server.messagesOfType('auth'), isEmpty);
    expect(server.rawMessages, everyElement(isNot(contains(_token))));

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 6));
  });

  testWidgets(
    'dialog continue sends token once to that host only; dropped link reconnects without sending token',
    (tester) async {
      final server = (await tester.runAsync(_TestWsBridge.start))!;
      addTearDown(() => tester.runAsync(server.stop));

      final dialedHosts = <String>[];
      tester.view.physicalSize = const Size(900, 1600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final ble = UniversalBleTransport(
        adapter: FakeBleAdapter(),
        scanTimeout: const Duration(minutes: 5),
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            realTransportProvider.overrideWithValue(ble),
            launchAutoConnectEnabledProvider.overrideWithValue(false),
            lanInterfaceProbeProvider.overrideWithValue(() async => true),
            lanDiscoveryProvider.overrideWithValue(
              () async => [
                WmrWsEndpoint(
                  host: '192.0.2.10',
                  candidateHosts: const ['192.0.2.11'],
                  port: server.port,
                  bridgeId: _bridgeId,
                ),
              ],
            ),
            knownBridgeStoreProvider.overrideWithValue(
              MemoryKnownBridgeStore(),
            ),
            bridgeTokenStoreProvider.overrideWithValue(
              BridgeTokenStore(MemorySecureTokenBackend()),
            ),
            reconnectPolicyProvider.overrideWithValue(
              const ReconnectPolicy(
                baseDelay: Duration(milliseconds: 20),
                maxDelay: Duration(milliseconds: 40),
                maxAttempts: 2,
              ),
            ),
            wifiTransportFactoryProvider.overrideWithValue(
              (endpoint) => WmrWsTransport(
                endpoints: [endpoint],
                connector: (uri) {
                  dialedHosts.add(uri.host);
                  if (uri.host == '192.0.2.11') {
                    return Future<WebSocket>.error(
                      const SocketException('unreachable'),
                    );
                  }
                  return _connectRealWs(server.url);
                },
              ),
            ),
            streamModeProvider.overrideWith(RawModeNotifier.new),
          ],
          child: const MaterialApp(home: ConnectScreen()),
        ),
      );
      await tester.pump();
      await tester.tap(find.text('Wi-Fi'));
      await tester.pump();

      await tester.enterText(find.byKey(const Key('wifi-token')), _token);
      await tester.tap(find.byKey(const Key('wifi-ble-fallback')));
      await tester.pump();

      await tester.tap(find.byKey(const Key('wifi-discover')));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump();

      await tester.tap(
        find.byKey(Key('wifi-lan-connect-192.0.2.10:${server.port}')),
      );
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 200)),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(
        find.byKey(const Key('legacy-bridge-consent-dialog')),
        findsOneWidget,
      );
      expect(server.messagesOfType('auth'), isEmpty);

      dialedHosts.clear();
      await tester.tap(find.byKey(const Key('legacy-consent-continue')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 200)),
      );
      await tester.pump();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 150)),
      );
      await tester.pump();
      expect(
        find.byKey(const Key('legacy-bridge-consent-dialog')),
        findsNothing,
      );

      // Connected using one-shot consent, dialing ONLY 192.0.2.10 (never .11).
      expect(dialedHosts, ['192.0.2.10']);
      expect(server.messagesOfType('auth'), hasLength(1));
      expect(server.messagesOfType('auth').single['token'], _token);

      final beforeDropConnects = server.connectCount;
      await tester.runAsync(() async {
        await server.dropClients();
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
      await tester.pump();
      // Advance FakeAsync so the reconnect timer fires, then let real WS I/O
      // complete.
      await tester.pump(const Duration(milliseconds: 50));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 200)),
      );
      await tester.pump();

      expect(server.connectCount, greaterThan(beforeDropConnects));
      // Reconnect must NOT send the token again and must NOT reopen the dialog.
      expect(server.messagesOfType('auth'), hasLength(1));
      expect(
        find.byKey(const Key('legacy-bridge-consent-dialog')),
        findsNothing,
      );

      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 6));
    },
  );

  testWidgets(
    'dialog appears after user tap even when BLE fallback carries the session',
    (tester) async {
      final server = (await tester.runAsync(_TestWsBridge.start))!;
      addTearDown(() => tester.runAsync(server.stop));

      final adapter = _BleEndpointAdapter(
        port: server.port,
        host: '192.0.2.10',
      );
      final ble = UniversalBleTransport(
        adapter: adapter,
        scanTimeout: const Duration(minutes: 5),
      );
      final tokenStore = BridgeTokenStore(MemorySecureTokenBackend());
      await tokenStore.save(
        bridgeId: _bridgeId,
        hosts: const ['192.0.2.10'],
        token: _token,
      );

      tester.view.physicalSize = const Size(900, 1600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            realTransportProvider.overrideWithValue(ble),
            launchAutoConnectEnabledProvider.overrideWithValue(false),
            lanInterfaceProbeProvider.overrideWithValue(() async => true),
            lanDiscoveryProvider.overrideWithValue(() async => const []),
            knownBridgeStoreProvider.overrideWithValue(
              MemoryKnownBridgeStore(),
            ),
            bridgeTokenStoreProvider.overrideWithValue(tokenStore),
            compositeWifiTransportFactoryProvider.overrideWith((ref) {
              return (endpoint) {
                final composite = CompositeBleTransport(
                  tcp: WmrWsTransport(
                    endpoints: [endpoint],
                    connector: (_) => _connectRealWs(server.url),
                  ),
                  ble: ble,
                  upgradeInterval: Duration.zero,
                  disposeBle: false,
                  onUnverifiedBridge: (refusal) => ref
                      .read(realDeviceProvider.notifier)
                      .reportUnverifiedBridge(refusal),
                );
                return WifiLink(
                  composite,
                  activeLeg: () => switch (composite.activeLegFor(
                    endpoint.resolvedDeviceId,
                  )) {
                    CompositeLeg.tcp => WifiLinkLeg.tcp,
                    CompositeLeg.ble => WifiLinkLeg.ble,
                    null => null,
                  },
                );
              };
            }),
            streamModeProvider.overrideWith(RawModeNotifier.new),
          ],
          child: const MaterialApp(home: ConnectScreen()),
        ),
      );
      await tester.pump();
      await tester.tap(find.text('Wi-Fi'));
      await tester.pump();

      await tester.enterText(find.byKey(const Key('wifi-host')), '192.0.2.10');
      await tester.enterText(
        find.byKey(const Key('wifi-port')),
        '${server.port}',
      );
      await tester.enterText(find.byKey(const Key('wifi-token')), _token);

      await tester.ensureVisible(find.text('Connect over Wi-Fi'));
      await tester.pump();
      await tester.tap(find.text('Connect over Wi-Fi'));
      await tester.pump();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 150)),
      );
      await tester.pump();
      adapter.emitScanResult(
        const BleScanResult(
          deviceId: 'ble-pi-1',
          name: 'WMR Bridge',
          rssi: -45,
        ),
      );
      await tester.pump();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 200)),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      final container = ProviderScope.containerOf(
        tester.element(find.byType(ConnectScreen)),
      );
      final state = container.read(realDeviceProvider);
      expect(state.connected, isTrue);
      expect(state.wifiLeg, WifiLinkLeg.ble);
      expect(
        find.byKey(const Key('legacy-bridge-consent-dialog')),
        findsOneWidget,
      );
      expect(server.messagesOfType('auth'), isEmpty);

      await tester.tap(find.byKey(const Key('legacy-consent-cancel')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(container.read(realDeviceProvider).connected, isTrue);
      expect(server.messagesOfType('auth'), isEmpty);

      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 6));
    },
  );

  test(
    'challenge auth_failed in app composite leaves saved token in store',
    () => HttpOverrides.runWithHttpOverrides(() async {
      final server = await _TestWsBridge.start(challengeReject: true);
      addTearDown(server.stop);

      final adapter = _BleEndpointAdapter(
        port: server.port,
        host: '192.0.2.10',
      );
      final ble = UniversalBleTransport(
        adapter: adapter,
        scanTimeout: const Duration(minutes: 5),
      );
      final tokenBackend = MemorySecureTokenBackend();
      final tokenStore = BridgeTokenStore(tokenBackend);
      await tokenStore.save(
        bridgeId: _bridgeId,
        hosts: const ['192.0.2.10'],
        token: _token,
      );

      final container = ProviderContainer(
        overrides: [
          realTransportProvider.overrideWithValue(ble),
          lanInterfaceProbeProvider.overrideWithValue(() async => true),
          bridgeTokenStoreProvider.overrideWithValue(tokenStore),
          knownBridgeStoreProvider.overrideWithValue(MemoryKnownBridgeStore()),
          bleHandoffTransportFactoryProvider.overrideWith((ref) {
            return (bleTransport) => CompositeBleTransport(
              tcp: WmrWsTransport(
                endpoints: const [],
                connector: (_) => WebSocket.connect(
                  server.url,
                  protocols: const [wmrWsSubprotocol],
                ),
              ),
              ble: bleTransport,
              upgradeInterval: const Duration(milliseconds: 20),
              upgradeRetryDelay: Duration.zero,
              authRetryBackoff: const Duration(milliseconds: 10),
              authRetryBackoffMax: const Duration(milliseconds: 20),
              authMaxAttempts: 2,
              disposeBle: false,
              onTokenInvalidated: (bridgeId, hosts) => unawaited(
                ref
                    .read(bridgeTokenStoreProvider)
                    .clear(bridgeId: bridgeId, hosts: hosts),
              ),
              onTokenMismatch: (bridgeId) => ref
                  .read(realDeviceProvider.notifier)
                  .reportTokenMismatch(bridgeId),
            );
          }),
        ],
      );
      addTearDown(container.dispose);

      await container.read(realDeviceProvider.notifier).connect('ble-pi-1');
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while (!(container.read(realDeviceProvider).status.message ?? '')
              .toLowerCase()
              .contains('token mismatch') &&
          DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }

      expect(
        container.read(realDeviceProvider).status.message,
        contains('Wi-Fi token mismatch'),
      );
      expect(
        await tokenStore.load(bridgeId: _bridgeId, host: '192.0.2.10'),
        _token,
      );
      expect(server.rawMessages, everyElement(isNot(contains(_token))));
    }, _PassthroughHttpOverrides()),
  );
}
