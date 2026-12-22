import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:wmr_companion/wmr_companion.dart';
import 'package:wmr_core/ble/ble_transport.dart';
import 'package:wmr_core/ble/fake_transport.dart';
import 'package:wmr_core/protocol/gatt.dart';
import 'package:wmr_ws/wmr_ws.dart';

const _bridgeId = 'wmr-pi-0123456789';
const _token = 'k3J9-test-token-not-a-secret';
const _bleDeviceId = 'ble-bridge-1';

enum _MiniPiMode {
  oldBridge,
  challenge,
  challengeWrongServerProof,
  challengeReject,
  challengeClose4401,
  legacyReject,
}

class _MiniPiServer {
  _MiniPiServer._(this._server, this.mode, this.expectedToken, this.bridgeId);

  final HttpServer _server;
  _MiniPiMode mode;
  String expectedToken;
  final String bridgeId;
  final List<String> rawMessages = [];
  final Map<WebSocket, String> _nonces = {};
  int connectCount = 0;

  int get port => _server.port;
  String get url => 'ws://127.0.0.1:$port/wmr';

  static Future<_MiniPiServer> start({
    required _MiniPiMode mode,
    String expectedToken = _token,
    String bridgeId = _bridgeId,
  }) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final mini = _MiniPiServer._(server, mode, expectedToken, bridgeId);
    server.listen((request) async {
      final ws = await WebSocketTransformer.upgrade(
        request,
        protocolSelector: (protocols) =>
            protocols.contains(wmrWsSubprotocol) ? wmrWsSubprotocol : null,
      );
      mini.connectCount++;
      final nonce = generateWmrWsAuthNonce();
      mini._nonces[ws] = nonce;
      ws.listen(
        (dynamic data) => mini._onMessage(ws, data),
        onDone: () => mini._nonces.remove(ws),
        onError: (Object _) => mini._nonces.remove(ws),
      );
      final isChallenge =
          mini.mode == _MiniPiMode.challenge ||
          mini.mode == _MiniPiMode.challengeWrongServerProof ||
          mini.mode == _MiniPiMode.challengeReject ||
          mini.mode == _MiniPiMode.challengeClose4401;
      ws.add(
        jsonEncode({
          'type': 'hello',
          'protocol': 1,
          'transport': 'wifi',
          'device': 'wmr-pi',
          'bridge_id': mini.bridgeId,
          'version': '0.3.0-test',
          'hostname': 'mini-pi',
          'authRequired': true,
          if (isChallenge) 'authMode': 'challenge',
          if (isChallenge) 'authNonce': nonce,
          if (mini.mode == _MiniPiMode.oldBridge ||
              mini.mode == _MiniPiMode.legacyReject)
            'authMode': 'token',
          'streams': const ['raw', 'decoded', 'batched'],
          'recordSize': 56,
          'batchMax': 9,
          'fragmentCapacity': 244,
        }),
      );
    });
    return mini;
  }

  void _onMessage(WebSocket ws, dynamic data) {
    if (data is! String) return;
    rawMessages.add(data);
    final decoded = jsonDecode(data);
    if (decoded is! Map<String, Object?>) return;
    switch (decoded['type']) {
      case 'auth':
        switch (mode) {
          case _MiniPiMode.oldBridge:
            ws.add(jsonEncode({'type': 'auth_ok'}));
          case _MiniPiMode.legacyReject:
          case _MiniPiMode.challengeReject:
            ws.add(jsonEncode({'type': 'error', 'code': 'auth_failed'}));
            unawaited(ws.close(4401, 'auth_failed'));
          case _MiniPiMode.challengeClose4401:
            unawaited(ws.close(4401, 'auth_failed'));
          case _MiniPiMode.challenge:
          case _MiniPiMode.challengeWrongServerProof:
            final serverNonce = _nonces[ws]!;
            final clientNonce = decoded['clientNonce'];
            final proof = decoded['proof'];
            final bid = decoded['bridge_id'];
            if (decoded['version'] != 2 ||
                bid != bridgeId ||
                clientNonce is! String ||
                proof is! String ||
                !constantTimeEquals(
                  proof,
                  computeWmrWsClientProof(
                    token: expectedToken,
                    bridgeId: bridgeId,
                    serverNonce: serverNonce,
                    clientNonce: clientNonce,
                  ),
                )) {
              ws.add(jsonEncode({'type': 'error', 'code': 'auth_failed'}));
              unawaited(ws.close(4401, 'auth_failed'));
              return;
            }
            var serverProof = computeWmrWsServerProof(
              token: expectedToken,
              bridgeId: bridgeId,
              clientNonce: clientNonce,
              serverNonce: serverNonce,
            );
            if (mode == _MiniPiMode.challengeWrongServerProof) {
              serverProof = serverProof.startsWith('0')
                  ? '1${serverProof.substring(1)}'
                  : '0${serverProof.substring(1)}';
            }
            ws.add(
              jsonEncode({
                'type': 'auth_ok',
                'version': 2,
                'proof': serverProof,
              }),
            );
        }
      case 'ping':
        ws.add(
          jsonEncode({
            'type': 'pong',
            'id': decoded['id'],
            't': decoded['t'],
            'serverTimeUs': 1000,
          }),
        );
      case 'subscribe':
        ws.add(
          jsonEncode({
            'type': 'subscribed',
            'stream': decoded['stream'],
            'recordSize': 56,
            'batchMax': 9,
            'fragmentCapacity': 244,
          }),
        );
      case 'close':
        unawaited(ws.close(1000, 'bye'));
    }
  }

  Future<void> stop() => _server.close(force: true);
}

Uint8List _ff16Doc({
  required List<String> hosts,
  required int port,
  bool authRequired = true,
  String bridgeId = _bridgeId,
}) => Uint8List.fromList(
  utf8.encode(
    jsonEncode({
      'type': 'wmr_ble_endpoint',
      'bridge_id': bridgeId,
      'hosts': hosts,
      'port': port,
      'path': '/wmr',
      'authRequired': authRequired,
    }),
  ),
);

Uint8List _ff13Token(String token) => Uint8List.fromList(
  utf8.encode(jsonEncode({'type': 'wmr_ble_session', 'token': token})),
);

Future<void> _waitFor(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 5),
  String reason = 'condition timed out',
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail(reason);
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

void main() {
  test(
    'composite skips look-alike candidate and lands on real challenge bridge',
    () async {
      final lookAlike = await _MiniPiServer.start(mode: _MiniPiMode.oldBridge);
      final realBridge = await _MiniPiServer.start(mode: _MiniPiMode.challenge);
      addTearDown(lookAlike.stop);
      addTearDown(realBridge.stop);

      final endpoint = WmrWsEndpoint(
        host: '192.0.2.10',
        candidateHosts: const ['192.0.2.20'],
        port: realBridge.port,
        bridgeId: _bridgeId,
        token: _token,
      );
      final tcp = WmrWsTransport(
        endpoints: [endpoint],
        connector: (uri) => WebSocket.connect(
          uri.host == '192.0.2.10' ? lookAlike.url : realBridge.url,
          protocols: const [wmrWsSubprotocol],
        ),
      );
      final ble = FakeTransport(devices: const []);
      final unverified = <UnverifiedBridgeRefusal>[];
      final invalidated = <String>[];
      final mismatches = <String>[];
      final composite = CompositeBleTransport(
        tcp: tcp,
        ble: ble,
        onUnverifiedBridge: unverified.add,
        onTokenInvalidated: (id, _) => invalidated.add(id),
        onTokenMismatch: mismatches.add,
      );
      addTearDown(composite.dispose);

      await composite.connect(endpoint.resolvedDeviceId);

      expect(
        composite.activeLegFor(endpoint.resolvedDeviceId),
        CompositeLeg.tcp,
      );
      expect(lookAlike.rawMessages, isEmpty);
      expect(realBridge.rawMessages, everyElement(isNot(contains(_token))));
      expect(unverified, isEmpty);
      expect(invalidated, isEmpty);
      expect(mismatches, isEmpty);
    },
  );

  test(
    'unreachable last host does not hide identity failure in composite',
    () async {
      final lookAlike = await _MiniPiServer.start(mode: _MiniPiMode.oldBridge);
      addTearDown(lookAlike.stop);

      final first = WmrWsEndpoint(
        host: '192.0.2.10',
        port: lookAlike.port,
        bridgeId: _bridgeId,
        token: _token,
      );
      final second = WmrWsEndpoint(
        host: '192.0.2.99',
        port: lookAlike.port,
        bridgeId: _bridgeId,
        token: _token,
      );
      final tcp = WmrWsTransport(
        endpoints: [first, second],
        connector: (uri) {
          if (uri.host == '192.0.2.10') {
            return WebSocket.connect(
              lookAlike.url,
              protocols: const [wmrWsSubprotocol],
            );
          }
          // Hang until slice timeout so TimeoutException hits last candidate.
          return Completer<WebSocket>().future;
        },
      );
      final ble = FakeTransport(devices: const []);
      final unverified = <UnverifiedBridgeRefusal>[];
      final composite = CompositeBleTransport(
        tcp: tcp,
        ble: ble,
        tcpProbeBudget: const Duration(milliseconds: 400),
        tcpCandidateShareCap: const Duration(milliseconds: 200),
        onUnverifiedBridge: unverified.add,
      );
      addTearDown(composite.dispose);

      // Connect via multi-host endpoint where second host hangs/times out.
      final multi = WmrWsEndpoint(
        host: '192.0.2.10',
        candidateHosts: const ['192.0.2.99'],
        port: lookAlike.port,
        bridgeId: _bridgeId,
        token: _token,
      );
      tcp.registerEndpoint(multi);

      await expectLater(
        composite.connect(multi.resolvedDeviceId),
        throwsA(
          isA<WmrWsAuthException>()
              .having(
                (e) => e.failure,
                'failure',
                WmrWsAuthFailure.unverifiedBridge,
              )
              .having((e) => e.host, 'host', '192.0.2.10'),
        ),
      );
      expect(unverified, hasLength(1));
      expect(unverified.single.host, '192.0.2.10');
      expect(unverified.single.port, lookAlike.port);
      expect(unverified.single.bridgeId, _bridgeId);
      expect(lookAlike.rawMessages, isEmpty);
    },
  );

  test(
    'onUnverifiedBridge fires even when BLE fallback carries the session',
    () async {
      final lookAlike = await _MiniPiServer.start(mode: _MiniPiMode.oldBridge);
      addTearDown(lookAlike.stop);

      final endpoint = WmrWsEndpoint(
        host: '192.0.2.10',
        port: lookAlike.port,
        bridgeId: _bridgeId,
        token: _token,
      );
      final tcp = WmrWsTransport(
        endpoints: [endpoint],
        connector: (_) => WebSocket.connect(
          lookAlike.url,
          protocols: const [wmrWsSubprotocol],
        ),
      );
      final ble = FakeTransport(
        devices: const [
          FakeDevice(
            id: _bleDeviceId,
            name: 'WMR Bridge',
            services: [
              BleServiceInfo(
                uuid: wmrBridgeServiceUuid,
                characteristicUuids: [
                  wmrBridgeBatchedCharUuid,
                  wmrBridgeConfigCharUuid,
                  wmrBridgeVersionCharUuid,
                ],
              ),
            ],
          ),
        ],
      );
      ble.onRead = (_, ch) {
        if (ch.toLowerCase() == wmrBridgeVersionCharUuid) {
          return _ff16Doc(hosts: const ['192.0.2.10'], port: lookAlike.port);
        }
        return _ff13Token(_token);
      };
      final unverified = <UnverifiedBridgeRefusal>[];
      final invalidated = <String>[];
      final mismatches = <String>[];
      final composite = CompositeBleTransport(
        tcp: tcp,
        ble: ble,
        upgradeInterval: Duration.zero,
        onUnverifiedBridge: unverified.add,
        onTokenInvalidated: (id, _) => invalidated.add(id),
        onTokenMismatch: mismatches.add,
      );
      addTearDown(composite.dispose);

      // Populate BLE scan hit so fallback can connect.
      await composite.scan().toList();
      await composite.connect(endpoint.resolvedDeviceId);

      expect(
        composite.activeLegFor(endpoint.resolvedDeviceId),
        CompositeLeg.ble,
      );
      expect(unverified, hasLength(1));
      expect(unverified.single.host, '192.0.2.10');
      expect(unverified.single.port, lookAlike.port);
      expect(unverified.single.bridgeId, _bridgeId);
      expect(invalidated, isEmpty);
      expect(mismatches, isEmpty);
      expect(lookAlike.rawMessages, isEmpty);
    },
  );

  test('upgrade probe identity failure keeps BLE up, backs off without onTokenMismatch/onTokenInvalidated, and resets on proven connect', () async {
    final server = await _MiniPiServer.start(
      mode: _MiniPiMode.challengeWrongServerProof,
    );
    addTearDown(server.stop);

    final tcp = WmrWsTransport(
      endpoints: const [],
      connector: (_) =>
          WebSocket.connect(server.url, protocols: const [wmrWsSubprotocol]),
    );
    final ble = FakeTransport(
      devices: const [
        FakeDevice(
          id: _bleDeviceId,
          name: 'WMR Bridge',
          services: [
            BleServiceInfo(
              uuid: wmrBridgeServiceUuid,
              characteristicUuids: [
                wmrBridgeBatchedCharUuid,
                wmrBridgeConfigCharUuid,
                wmrBridgeVersionCharUuid,
              ],
            ),
          ],
        ),
      ],
    );
    ble.onRead = (_, ch) {
      if (ch.toLowerCase() == wmrBridgeVersionCharUuid) {
        return _ff16Doc(hosts: const ['192.0.2.10'], port: server.port);
      }
      return _ff13Token(_token);
    };
    final invalidated = <String>[];
    final mismatches = <String>[];
    final unverified = <UnverifiedBridgeRefusal>[];
    final composite = CompositeBleTransport(
      tcp: tcp,
      ble: ble,
      upgradeInterval: const Duration(milliseconds: 15),
      upgradeRetryDelay: Duration.zero,
      authRetryBackoff: const Duration(milliseconds: 20),
      authRetryBackoffMax: const Duration(milliseconds: 40),
      authMaxAttempts: 2,
      onTokenInvalidated: (id, _) => invalidated.add(id),
      onTokenMismatch: mismatches.add,
      onUnverifiedBridge: unverified.add,
    );
    addTearDown(composite.dispose);

    await composite.connect(_bleDeviceId);
    // Wait for at least 4 failed identity probes (> authMaxAttempts = 2).
    await _waitFor(
      () => server.connectCount >= 4,
      reason: 'expected repeated identity-backed-off probes',
    );

    expect(composite.activeLegFor(_bleDeviceId), CompositeLeg.ble);
    expect(invalidated, isEmpty);
    expect(mismatches, isEmpty);
    expect(unverified, isEmpty);
    expect(server.rawMessages, everyElement(isNot(contains(_token))));

    // Now switch server to real challenge mode: next probe must succeed and
    // reset the identity backoff counter.
    server.mode = _MiniPiMode.challenge;
    await _waitFor(
      () => composite.activeLegFor(_bleDeviceId) == CompositeLeg.tcp,
      reason: 'did not upgrade once real bridge answered with valid proof',
    );
    expect(invalidated, isEmpty);
    expect(mismatches, isEmpty);
  });

  test('challenge auth_failed does not call onTokenInvalidated; FF13 fresh token still replaces it', () async {
    final server = await _MiniPiServer.start(mode: _MiniPiMode.challenge);
    server.expectedToken = 'fresh-token-from-ff13';
    addTearDown(server.stop);

    final tcp = WmrWsTransport(
      endpoints: const [],
      connector: (_) =>
          WebSocket.connect(server.url, protocols: const [wmrWsSubprotocol]),
    );
    var ff13Reads = 0;
    final ble = FakeTransport(
      devices: const [
        FakeDevice(
          id: _bleDeviceId,
          name: 'WMR Bridge',
          services: [
            BleServiceInfo(
              uuid: wmrBridgeServiceUuid,
              characteristicUuids: [
                wmrBridgeBatchedCharUuid,
                wmrBridgeConfigCharUuid,
                wmrBridgeVersionCharUuid,
              ],
            ),
          ],
        ),
      ],
    );
    ble.onRead = (_, ch) {
      if (ch.toLowerCase() == wmrBridgeVersionCharUuid) {
        return _ff16Doc(hosts: const ['192.0.2.10'], port: server.port);
      }
      ff13Reads++;
      return _ff13Token(ff13Reads == 1 ? _token : 'fresh-token-from-ff13');
    };
    final invalidated = <String>[];
    final learned = <String>[];
    final composite = CompositeBleTransport(
      tcp: tcp,
      ble: ble,
      upgradeInterval: const Duration(milliseconds: 15),
      upgradeRetryDelay: Duration.zero,
      authRetryBackoff: const Duration(hours: 1),
      onTokenInvalidated: (id, _) => invalidated.add(id),
      onTokenLearned: (_, _, _, tok) => learned.add(tok),
    );
    addTearDown(composite.dispose);

    await composite.connect(_bleDeviceId);
    await _waitFor(
      () => composite.activeLegFor(_bleDeviceId) == CompositeLeg.tcp,
      reason: 'expected FF13 refreshed token to authenticate over challenge',
    );

    expect(invalidated, isEmpty);
    expect(learned, [_token, 'fresh-token-from-ff13']);
    expect(
      server.rawMessages,
      everyElement(isNot(contains('fresh-token-from-ff13'))),
    );
    expect(server.rawMessages, everyElement(isNot(contains(_token))));
  });

  test('challenge close 4401 / rate-limit auth_failed never invalidates saved token but still reports mismatch at cap', () async {
    final server = await _MiniPiServer.start(
      mode: _MiniPiMode.challengeClose4401,
    );
    addTearDown(server.stop);

    final tcp = WmrWsTransport(
      endpoints: const [],
      connector: (_) =>
          WebSocket.connect(server.url, protocols: const [wmrWsSubprotocol]),
    );
    final ble = FakeTransport(
      devices: const [
        FakeDevice(
          id: _bleDeviceId,
          name: 'WMR Bridge',
          services: [
            BleServiceInfo(
              uuid: wmrBridgeServiceUuid,
              characteristicUuids: [
                wmrBridgeBatchedCharUuid,
                wmrBridgeConfigCharUuid,
                wmrBridgeVersionCharUuid,
              ],
            ),
          ],
        ),
      ],
    );
    ble.onRead = (_, ch) {
      if (ch.toLowerCase() == wmrBridgeVersionCharUuid) {
        return _ff16Doc(hosts: const ['192.0.2.10'], port: server.port);
      }
      return _ff13Token(_token);
    };
    final invalidated = <String>[];
    final mismatches = <String>[];
    final composite = CompositeBleTransport(
      tcp: tcp,
      ble: ble,
      upgradeInterval: const Duration(milliseconds: 15),
      upgradeRetryDelay: Duration.zero,
      authRetryBackoff: const Duration(milliseconds: 10),
      authRetryBackoffMax: const Duration(milliseconds: 20),
      authMaxAttempts: 2,
      onTokenInvalidated: (id, _) => invalidated.add(id),
      onTokenMismatch: mismatches.add,
    );
    addTearDown(composite.dispose);

    await composite.connect(_bleDeviceId);
    await _waitFor(
      () => mismatches.isNotEmpty,
      reason: 'expected mismatch notice after cap',
    );

    expect(invalidated, isEmpty);
    expect(mismatches, [_bridgeId]);
    expect(composite.activeLegFor(_bleDeviceId), CompositeLeg.ble);
  });

  test(
    'legacy token exchange auth_failed still calls onTokenInvalidated',
    () async {
      final server = await _MiniPiServer.start(mode: _MiniPiMode.legacyReject);
      addTearDown(server.stop);

      final tcp = WmrWsTransport(
        endpoints: const [],
        connector: (_) =>
            WebSocket.connect(server.url, protocols: const [wmrWsSubprotocol]),
      );
      final ble = FakeTransport(
        devices: const [
          FakeDevice(
            id: _bleDeviceId,
            name: 'WMR Bridge',
            services: [
              BleServiceInfo(
                uuid: wmrBridgeServiceUuid,
                characteristicUuids: [
                  wmrBridgeBatchedCharUuid,
                  wmrBridgeConfigCharUuid,
                  wmrBridgeVersionCharUuid,
                ],
              ),
            ],
          ),
        ],
      );
      ble.onRead = (_, ch) {
        if (ch.toLowerCase() == wmrBridgeVersionCharUuid) {
          // Loopback host so legacy token exchange runs without consent.
          return _ff16Doc(hosts: const ['127.0.0.1'], port: server.port);
        }
        return _ff13Token(_token);
      };
      final invalidated = <String>[];
      final composite = CompositeBleTransport(
        tcp: tcp,
        ble: ble,
        upgradeInterval: const Duration(milliseconds: 15),
        upgradeRetryDelay: Duration.zero,
        authRetryBackoff: const Duration(hours: 1),
        onTokenInvalidated: (id, _) => invalidated.add(id),
      );
      addTearDown(composite.dispose);

      await composite.connect(_bleDeviceId);
      await _waitFor(
        () => invalidated.isNotEmpty,
        reason: 'expected legacy auth_failed to invalidate token',
      );
      expect(invalidated, [_bridgeId]);
    },
  );
}
