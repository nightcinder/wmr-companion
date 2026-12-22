import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:wmr_core/ble/ble_transport.dart';
import 'package:wmr_core/protocol/gatt.dart';
import 'package:wmr_ws/wmr_ws.dart';

import 'fake_pi_server.dart';

void main() {
  // Synthetic shared test vector from brief / WMR_Bridge P6 spec.
  const vectorToken = 'k3J9-test-token-not-a-secret';
  const vectorBridgeId = 'wmr-pi-0123456789';
  const vectorServerNonce =
      '00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff';
  const vectorClientNonce =
      'ffeeddccbbaa99887766554433221100ffeeddccbbaa99887766554433221100';
  const vectorClientProof =
      '08de35acbd4fa76c6159c216a9e8914739e3d909f82a77995602545361ae4b31';
  const vectorServerProof =
      '08bbf78ffef7f77fb2e7ac1d86cf35db0d473f77644c5b3f7f24dce637d0a90f';

  WmrWsConnector connectTo(FakePiServer server) =>
      (_) => WebSocket.connect(server.url, protocols: const [wmrWsSubprotocol]);

  void expectTokenNeverReceived(FakePiServer server, String token) {
    for (final raw in server.rawMessages) {
      expect(
        raw,
        isNot(contains(token)),
        reason: 'token must never appear on the wire',
      );
    }
  }

  group('shared test vector and helpers', () {
    test('client and server HMAC-SHA256 proofs match the shared vector', () {
      final clientProof = computeWmrWsClientProof(
        token: vectorToken,
        bridgeId: vectorBridgeId,
        serverNonce: vectorServerNonce,
        clientNonce: vectorClientNonce,
      );
      final serverProof = computeWmrWsServerProof(
        token: vectorToken,
        bridgeId: vectorBridgeId,
        clientNonce: vectorClientNonce,
        serverNonce: vectorServerNonce,
      );
      expect(clientProof, vectorClientProof);
      expect(serverProof, vectorServerProof);
    });

    test(
      'constantTimeEquals handles equal, differing, and mismatched lengths',
      () {
        expect(
          constantTimeEquals(vectorServerProof, vectorServerProof),
          isTrue,
        );
        expect(
          constantTimeEquals(vectorServerProof, vectorClientProof),
          isFalse,
        );
        expect(constantTimeEquals('abc', 'abcd'), isFalse);
        expect(constantTimeEquals('', ''), isTrue);
      },
    );

    test('isValidWmrWsAuthNonce requires 64 lowercase hex characters', () {
      expect(isValidWmrWsAuthNonce(vectorServerNonce), isTrue);
      expect(isValidWmrWsAuthNonce(vectorServerNonce.toUpperCase()), isFalse);
      expect(isValidWmrWsAuthNonce(vectorServerNonce.substring(1)), isFalse);
      expect(isValidWmrWsAuthNonce('${vectorServerNonce}0'), isFalse);
      expect(
        isValidWmrWsAuthNonce('g${vectorServerNonce.substring(1)}'),
        isFalse,
      );
      expect(isValidWmrWsAuthNonce(''), isFalse);
    });

    test('isLoopbackHost matches 127.0.0.0/8, ::1, and localhost only', () {
      expect(isLoopbackHost('127.0.0.1'), isTrue);
      expect(isLoopbackHost('127.0.0.2'), isTrue);
      expect(isLoopbackHost('127.255.255.254'), isTrue);
      expect(isLoopbackHost('::1'), isTrue);
      expect(isLoopbackHost('[::1]'), isTrue);
      expect(isLoopbackHost('localhost'), isTrue);
      expect(isLoopbackHost('LOCALHOST'), isTrue);
      expect(isLoopbackHost('localhost.'), isTrue);

      expect(isLoopbackHost('192.0.2.10'), isFalse);
      expect(isLoopbackHost('128.0.0.1'), isFalse);
      expect(isLoopbackHost('wmr-pi.local'), isFalse);
      expect(isLoopbackHost('localhost.example'), isFalse);
      expect(isLoopbackHost('2001:db8::1'), isFalse);
    });
  });

  group('v2 challenge-response authentication', () {
    test(
      'end-to-end wire exchange matches the shared vector exactly',
      () async {
        final server = await FakePiServer.start(
          const FakePiOptions(
            authRequired: true,
            authMode: FakeAuthMode.challenge,
            expectedToken: vectorToken,
            bridgeId: vectorBridgeId,
            helloAuthNonce: vectorServerNonce,
          ),
        );
        addTearDown(server.stop);

        final endpoint = WmrWsEndpoint(
          host: '192.0.2.10',
          port: server.port,
          token: vectorToken,
          bridgeId: vectorBridgeId,
        );
        final transport = WmrWsTransport(
          endpoints: [endpoint],
          connector: connectTo(server),
          clientNonceGenerator: () => vectorClientNonce,
        );
        addTearDown(transport.dispose);

        await transport.connect(endpoint.resolvedDeviceId);

        final auth = server.messagesOfType('auth').single;
        expect(auth, {
          'type': 'auth',
          'version': 2,
          'bridge_id': vectorBridgeId,
          'clientNonce': vectorClientNonce,
          'proof': vectorClientProof,
        });
        expectTokenNeverReceived(server, vectorToken);
      },
    );

    test('two connects generate different random client nonces', () async {
      final server = await FakePiServer.start(
        const FakePiOptions(
          authRequired: true,
          authMode: FakeAuthMode.challenge,
          expectedToken: vectorToken,
          bridgeId: vectorBridgeId,
        ),
      );
      addTearDown(server.stop);

      final endpoint = WmrWsEndpoint(
        host: '192.0.2.10',
        port: server.port,
        token: vectorToken,
        bridgeId: vectorBridgeId,
      );
      final transport = WmrWsTransport(
        endpoints: [endpoint],
        connector: connectTo(server),
      );
      addTearDown(transport.dispose);

      await transport.connect(endpoint.resolvedDeviceId);
      await transport.disconnect(endpoint.resolvedDeviceId);
      await transport.connect(endpoint.resolvedDeviceId);

      final auths = server.messagesOfType('auth');
      expect(auths, hasLength(2));
      final nonce1 = auths[0]['clientNonce']! as String;
      final nonce2 = auths[1]['clientNonce']! as String;
      expect(isValidWmrWsAuthNonce(nonce1), isTrue);
      expect(isValidWmrWsAuthNonce(nonce2), isTrue);
      expect(nonce1, isNot(equals(nonce2)));
      expectTokenNeverReceived(server, vectorToken);
    });

    test(
      'wrong token is rejected by FakePiServer verifying client proof',
      () async {
        final server = await FakePiServer.start(
          const FakePiOptions(
            authRequired: true,
            authMode: FakeAuthMode.challenge,
            expectedToken: vectorToken,
            bridgeId: vectorBridgeId,
          ),
        );
        addTearDown(server.stop);

        const wrongToken = 'wrong-token-not-matching';
        final endpoint = WmrWsEndpoint(
          host: '192.0.2.10',
          port: server.port,
          token: wrongToken,
          bridgeId: vectorBridgeId,
        );
        final transport = WmrWsTransport(
          endpoints: [endpoint],
          connector: connectTo(server),
        );
        addTearDown(transport.dispose);

        await expectLater(
          transport.connect(endpoint.resolvedDeviceId),
          throwsA(
            isA<WmrWsAuthException>()
                .having((e) => e.failure, 'failure', WmrWsAuthFailure.rejected)
                .having((e) => e.usedChallenge, 'usedChallenge', isTrue),
          ),
        );
        expectTokenNeverReceived(server, wrongToken);
        expectTokenNeverReceived(server, vectorToken);
      },
    );

    test(
      'empty hello.bridge_id in challenge mode is a handshake error',
      () async {
        final server = await FakePiServer.start(
          const FakePiOptions(
            authRequired: true,
            authMode: FakeAuthMode.challenge,
            expectedToken: vectorToken,
            bridgeId: '',
          ),
        );
        addTearDown(server.stop);

        final endpoint = WmrWsEndpoint(
          host: '192.0.2.10',
          port: server.port,
          token: vectorToken,
        );
        final transport = WmrWsTransport(
          endpoints: [endpoint],
          connector: connectTo(server),
        );
        addTearDown(transport.dispose);

        await expectLater(
          transport.connect(endpoint.resolvedDeviceId),
          throwsA(isA<WmrWsHandshakeException>()),
        );
        expect(server.messagesOfType('auth'), isEmpty);
        expectTokenNeverReceived(server, vectorToken);
      },
    );

    test(
      'mismatched hello.bridge_id in challenge mode sends nothing',
      () async {
        final server = await FakePiServer.start(
          const FakePiOptions(
            authRequired: true,
            authMode: FakeAuthMode.challenge,
            expectedToken: vectorToken,
            bridgeId: 'wmr-pi-other',
          ),
        );
        addTearDown(server.stop);

        final endpoint = WmrWsEndpoint(
          host: '192.0.2.10',
          port: server.port,
          token: vectorToken,
          bridgeId: vectorBridgeId,
        );
        final transport = WmrWsTransport(
          endpoints: [endpoint],
          connector: connectTo(server),
        );
        addTearDown(transport.dispose);

        await expectLater(
          transport.connect(endpoint.resolvedDeviceId),
          throwsA(isA<WmrWsHandshakeException>()),
        );
        expect(server.messagesOfType('auth'), isEmpty);
        expectTokenNeverReceived(server, vectorToken);
      },
    );
  });

  group('server proof verification', () {
    for (final entry in <String, FakeAuthMode>{
      'wrong server proof': FakeAuthMode.challengeWrongServerProof,
      'auth_ok missing proof': FakeAuthMode.challengeNoProof,
      'auth_ok missing version 2': FakeAuthMode.challengeNoVersion,
    }.entries) {
      test(
        '${entry.key} fails connect, closes socket, passes no data',
        () async {
          final server = await FakePiServer.start(
            FakePiOptions(
              authRequired: true,
              authMode: entry.value,
              expectedToken: vectorToken,
              bridgeId: vectorBridgeId,
              sendBinaryAfterAuthOk: const [1, 2, 3, 4, 5, 6, 7, 8],
            ),
          );
          addTearDown(server.stop);

          final endpoint = WmrWsEndpoint(
            host: '192.0.2.10',
            port: server.port,
            token: vectorToken,
            bridgeId: vectorBridgeId,
          );
          final transport = WmrWsTransport(
            endpoints: [endpoint],
            connector: connectTo(server),
          );
          addTearDown(transport.dispose);

          await expectLater(
            transport.connect(endpoint.resolvedDeviceId),
            throwsA(
              isA<WmrWsAuthException>()
                  .having(
                    (e) => e.failure,
                    'failure',
                    WmrWsAuthFailure.serverProofInvalid,
                  )
                  .having((e) => e.usedChallenge, 'usedChallenge', isTrue),
            ),
          );
          expect(
            await transport.connectionState(endpoint.resolvedDeviceId).first,
            BleConnectionState.disconnected,
          );
          // Socket is closed and no subscribe is allowed on the failed session.
          expect(
            () => transport.subscribe(
              endpoint.resolvedDeviceId,
              wmrBridgeServiceUuid,
              wmrBridgeBatchedCharUuid,
            ),
            throwsStateError,
          );
          expect(
            transport.statsFor(endpoint.resolvedDeviceId).payloadMessages,
            0,
          );
          // Wait briefly for the server to observe the client close frame.
          await Future<void>.delayed(const Duration(milliseconds: 50));
          expect(server.clients, isEmpty);
          expectTokenNeverReceived(server, vectorToken);
        },
      );
    }
  });

  group('no silent downgrade and malformed nonce', () {
    final downgradeCases = <String, FakePiOptions>{
      'authMode absent': const FakePiOptions(
        authRequired: true,
        authMode: FakeAuthMode.accept,
        bridgeId: vectorBridgeId,
      ),
      'authMode token': const FakePiOptions(
        authRequired: true,
        authMode: FakeAuthMode.oldBridge,
        bridgeId: vectorBridgeId,
      ),
      'authMode unknown': const FakePiOptions(
        authRequired: true,
        authMode: FakeAuthMode.accept,
        helloAuthMode: 'future-mode',
        bridgeId: vectorBridgeId,
      ),
      'challenge with absent nonce': const FakePiOptions(
        authRequired: true,
        authMode: FakeAuthMode.accept,
        helloAuthMode: 'challenge',
        bridgeId: vectorBridgeId,
      ),
    };

    for (final entry in downgradeCases.entries) {
      test(
        '${entry.key} over non-loopback ws refuses without sending token',
        () async {
          final server = await FakePiServer.start(entry.value);
          addTearDown(server.stop);

          final endpoint = WmrWsEndpoint(
            host: '192.0.2.10',
            port: server.port,
            token: vectorToken,
            bridgeId: vectorBridgeId,
          );
          final transport = WmrWsTransport(
            endpoints: [endpoint],
            connector: connectTo(server),
          );
          addTearDown(transport.dispose);

          await expectLater(
            transport.connect(endpoint.resolvedDeviceId),
            throwsA(
              isA<WmrWsAuthException>()
                  .having(
                    (e) => e.failure,
                    'failure',
                    WmrWsAuthFailure.unverifiedBridge,
                  )
                  .having((e) => e.host, 'host', '192.0.2.10')
                  .having((e) => e.port, 'port', server.port)
                  .having((e) => e.bridgeId, 'bridgeId', vectorBridgeId),
            ),
          );
          expect(server.messagesOfType('auth'), isEmpty);
          expectTokenNeverReceived(server, vectorToken);
        },
      );
    }

    final malformedNonces = <String, FakePiOptions>{
      'non-hex string': const FakePiOptions(
        authRequired: true,
        authMode: FakeAuthMode.challengeMalformedNonce,
        helloAuthNonce: 'not-a-valid-nonce',
        bridgeId: vectorBridgeId,
      ),
      'uppercase hex': FakePiOptions(
        authRequired: true,
        authMode: FakeAuthMode.challengeMalformedNonce,
        helloAuthNonce: vectorServerNonce.toUpperCase(),
        bridgeId: vectorBridgeId,
      ),
      'wrong length': const FakePiOptions(
        authRequired: true,
        authMode: FakeAuthMode.challengeMalformedNonce,
        helloAuthNonce: '0011223344',
        bridgeId: vectorBridgeId,
      ),
      'empty string': const FakePiOptions(
        authRequired: true,
        authMode: FakeAuthMode.challengeMalformedNonce,
        helloAuthNonce: '',
        bridgeId: vectorBridgeId,
      ),
      'explicit null nonce': const FakePiOptions(
        authRequired: true,
        authMode: FakeAuthMode.challenge,
        includeNullAuthNonce: true,
        bridgeId: vectorBridgeId,
      ),
      'malformed nonce even with authMode token': const FakePiOptions(
        authRequired: true,
        authMode: FakeAuthMode.oldBridge,
        helloAuthNonce: 'zzzz',
        bridgeId: vectorBridgeId,
      ),
    };

    for (final entry in malformedNonces.entries) {
      test(
        'malformed nonce (${entry.key}) is always an error even with consent, loopback, or wss',
        () async {
          final server = await FakePiServer.start(entry.value);
          addTearDown(server.stop);

          for (final endpoint in [
            WmrWsEndpoint(
              host: '192.0.2.10',
              port: server.port,
              token: vectorToken,
              bridgeId: vectorBridgeId,
            ),
            WmrWsEndpoint(
              host: '127.0.0.1',
              port: server.port,
              token: vectorToken,
              bridgeId: vectorBridgeId,
            ),
            WmrWsEndpoint(
              host: '192.0.2.10',
              port: server.port,
              secure: true,
              token: vectorToken,
              bridgeId: vectorBridgeId,
            ),
          ]) {
            final transport = WmrWsTransport(
              endpoints: [endpoint],
              connector: connectTo(server),
            );
            addTearDown(transport.dispose);
            transport.allowLegacyTokenOnce(endpoint.host, endpoint.port);

            await expectLater(
              transport.connect(endpoint.resolvedDeviceId),
              throwsA(isA<WmrWsHandshakeException>()),
            );
          }
          expect(server.messagesOfType('auth'), isEmpty);
          expectTokenNeverReceived(server, vectorToken);
        },
      );
    }

    test(
      'loopback and wss allow legacy token when challenge is absent',
      () async {
        final server = await FakePiServer.start(
          const FakePiOptions(
            authRequired: true,
            authMode: FakeAuthMode.oldBridge,
            expectedToken: vectorToken,
            bridgeId: vectorBridgeId,
          ),
        );
        addTearDown(server.stop);

        for (final endpoint in [
          WmrWsEndpoint(
            host: '127.0.0.1',
            port: server.port,
            token: vectorToken,
            bridgeId: vectorBridgeId,
          ),
          WmrWsEndpoint(
            host: '127.2.3.4',
            port: server.port,
            token: vectorToken,
            bridgeId: vectorBridgeId,
          ),
          WmrWsEndpoint(
            host: '::1',
            port: server.port,
            token: vectorToken,
            bridgeId: vectorBridgeId,
          ),
          WmrWsEndpoint(
            host: 'localhost',
            port: server.port,
            token: vectorToken,
            bridgeId: vectorBridgeId,
          ),
          WmrWsEndpoint(
            host: '192.0.2.10',
            port: server.port,
            secure: true,
            token: vectorToken,
            bridgeId: vectorBridgeId,
          ),
        ]) {
          final transport = WmrWsTransport(
            endpoints: [endpoint],
            connector: connectTo(server),
          );
          addTearDown(transport.dispose);
          await transport.connect(endpoint.resolvedDeviceId);
          await transport.disconnect(endpoint.resolvedDeviceId);
        }
        expect(server.messagesOfType('auth'), hasLength(5));
      },
    );
  });

  group('one-shot legacy consent', () {
    test(
      'consumed on first dial; reconnect after drop does not send token',
      () async {
        final server = await FakePiServer.start(
          const FakePiOptions(
            authRequired: true,
            authMode: FakeAuthMode.oldBridge,
            expectedToken: vectorToken,
            bridgeId: vectorBridgeId,
          ),
        );
        addTearDown(server.stop);

        final endpoint = WmrWsEndpoint(
          host: '192.0.2.10',
          port: server.port,
          token: vectorToken,
          bridgeId: vectorBridgeId,
        );
        final transport = WmrWsTransport(
          endpoints: [endpoint],
          connector: connectTo(server),
        );
        addTearDown(transport.dispose);

        transport.allowLegacyTokenOnce('192.0.2.10', server.port);
        await transport.connect(endpoint.resolvedDeviceId);
        expect(server.messagesOfType('auth'), hasLength(1));
        expect(server.messagesOfType('auth').single['token'], vectorToken);

        // Server drops the connection; a subsequent reconnect must NOT send
        // the token again.
        await server.closeClients(1001, 'dropped');
        await Future<void>.delayed(const Duration(milliseconds: 50));

        await expectLater(
          transport.connect(endpoint.resolvedDeviceId),
          throwsA(
            isA<WmrWsAuthException>().having(
              (e) => e.failure,
              'failure',
              WmrWsAuthFailure.unverifiedBridge,
            ),
          ),
        );
        expect(server.messagesOfType('auth'), hasLength(1));
      },
    );

    test('another host of the same bridge never inherits consent', () async {
      final serverA = await FakePiServer.start(
        const FakePiOptions(
          authRequired: true,
          authMode: FakeAuthMode.oldBridge,
          expectedToken: vectorToken,
          bridgeId: vectorBridgeId,
        ),
      );
      addTearDown(serverA.stop);

      final endpoint = WmrWsEndpoint(
        host: '192.0.2.10',
        candidateHosts: const ['192.0.2.11'],
        port: serverA.port,
        token: vectorToken,
        bridgeId: vectorBridgeId,
      );
      final transport = WmrWsTransport(
        endpoints: [endpoint],
        connector: (uri) {
          if (uri.host == '192.0.2.10') {
            return Future<WebSocket>.error(
              const SocketException('host A unreachable'),
            );
          }
          return WebSocket.connect(
            serverA.url,
            protocols: const [wmrWsSubprotocol],
          );
        },
      );
      addTearDown(transport.dispose);

      // Consent is only for 192.0.2.10, which fails before hello.
      // 192.0.2.11 must NOT inherit it.
      transport.allowLegacyTokenOnce('192.0.2.10', serverA.port);
      await expectLater(
        transport.connect(endpoint.resolvedDeviceId),
        throwsA(
          isA<WmrWsAuthException>().having(
            (e) => e.failure,
            'failure',
            WmrWsAuthFailure.unverifiedBridge,
          ),
        ),
      );
      expect(serverA.messagesOfType('auth'), isEmpty);
      expectTokenNeverReceived(serverA, vectorToken);
    });
  });

  group('multi-host candidate error priority and skipping', () {
    test(
      'unreachable last host does not hide unverifiedBridge error',
      () async {
        final lookAlike = await FakePiServer.start(
          const FakePiOptions(
            authRequired: true,
            authMode: FakeAuthMode.oldBridge,
            bridgeId: vectorBridgeId,
          ),
        );
        addTearDown(lookAlike.stop);

        final endpoint = WmrWsEndpoint(
          host: '192.0.2.10',
          candidateHosts: const ['192.0.2.11'],
          port: lookAlike.port,
          token: vectorToken,
          bridgeId: vectorBridgeId,
        );
        final transport = WmrWsTransport(
          endpoints: [endpoint],
          connector: (uri) {
            if (uri.host == '192.0.2.10') {
              return WebSocket.connect(
                lookAlike.url,
                protocols: const [wmrWsSubprotocol],
              );
            }
            return Future<WebSocket>.error(
              const SocketException('host unreachable'),
            );
          },
        );
        addTearDown(transport.dispose);

        await expectLater(
          transport.connect(endpoint.resolvedDeviceId),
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
        expectTokenNeverReceived(lookAlike, vectorToken);
      },
    );

    test(
      'skips look-alike first host and lands on real challenge host',
      () async {
        final lookAlike = await FakePiServer.start(
          const FakePiOptions(
            authRequired: true,
            authMode: FakeAuthMode.oldBridge,
            bridgeId: vectorBridgeId,
          ),
        );
        addTearDown(lookAlike.stop);

        final realBridge = await FakePiServer.start(
          const FakePiOptions(
            authRequired: true,
            authMode: FakeAuthMode.challenge,
            expectedToken: vectorToken,
            bridgeId: vectorBridgeId,
          ),
        );
        addTearDown(realBridge.stop);

        final endpoint = WmrWsEndpoint(
          host: '192.0.2.10',
          candidateHosts: const ['192.0.2.20'],
          port: realBridge.port,
          token: vectorToken,
          bridgeId: vectorBridgeId,
        );
        final transport = WmrWsTransport(
          endpoints: [endpoint],
          connector: (uri) => WebSocket.connect(
            uri.host == '192.0.2.10' ? lookAlike.url : realBridge.url,
            protocols: const [wmrWsSubprotocol],
          ),
        );
        addTearDown(transport.dispose);

        await transport.connect(endpoint.resolvedDeviceId);

        expect(lookAlike.messagesOfType('auth'), isEmpty);
        expectTokenNeverReceived(lookAlike, vectorToken);
        expect(realBridge.messagesOfType('auth'), hasLength(1));
        expectTokenNeverReceived(realBridge, vectorToken);
      },
    );
  });

  group('unexpected handshake messages after ready', () {
    late FakePiServer server;
    late WmrWsTransport transport;
    late String id;

    /// Connects with challenge auth; [bridgeId] is the discovered identity.
    Future<void> connectReady({String? bridgeId = vectorBridgeId}) async {
      server = await FakePiServer.start(
        const FakePiOptions(
          authRequired: true,
          authMode: FakeAuthMode.challenge,
          expectedToken: vectorToken,
          bridgeId: vectorBridgeId,
        ),
      );
      addTearDown(server.stop);
      final endpoint = WmrWsEndpoint(
        host: '192.0.2.10',
        port: server.port,
        token: vectorToken,
        bridgeId: bridgeId,
      );
      id = endpoint.resolvedDeviceId;
      transport = WmrWsTransport(
        endpoints: [endpoint],
        connector: connectTo(server),
      );
      addTearDown(transport.dispose);
      await transport.connect(id);
    }

    /// The daemon handles messages in order, so a `status` reply proves that
    /// the message sent before it was handled and the session still works.
    Future<void> expectStillWorking() async {
      final status = await transport.status(id);
      expect(status.batches, 42);
      expect(server.clients.single.readyState, WebSocket.open);
      expect(
        await transport.connectionState(id).first,
        BleConnectionState.connected,
      );
    }

    /// Sends a `hello` from another bridge and expects one `disconnected`.
    Future<void> expectOtherBridgeEndsSession() async {
      final states = <BleConnectionState>[];
      final disconnected = Completer<void>();
      final sub = transport.connectionState(id).listen((state) {
        states.add(state);
        if (state == BleConnectionState.disconnected &&
            !disconnected.isCompleted) {
          disconnected.complete();
        }
      });
      addTearDown(sub.cancel);
      await Future<void>.delayed(Duration.zero);

      server.sendText(
        const FakePiOptions(bridgeId: 'wmr-pi-other').helloJson(),
      );
      await disconnected.future.timeout(const Duration(seconds: 2));
      // Leave time for the socket close to report a second time.
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(states, [
        BleConnectionState.connected,
        BleConnectionState.disconnected,
      ]);
      expect(transport.helloFor(id), isNull);
      expect(server.clients, isEmpty);
    }

    test('an auth_failed error is counted and the session goes on', () async {
      await connectReady();
      server.sendText({'type': 'error', 'code': 'auth_failed'});
      await expectStillWorking();
      expect(transport.statsFor(id).controlErrors, 1);
    });

    test('a malformed hello is counted and the session goes on', () async {
      await connectReady();
      server.sendText({'type': 'hello', 'protocol': 'not a number'});
      await expectStillWorking();
      expect(transport.statsFor(id).unexpectedMessages, 1);
      expect(transport.helloFor(id)?.bridgeId, vectorBridgeId);
    });

    test('a hello from another bridge reports disconnected once', () async {
      await connectReady();
      await expectOtherBridgeEndsSession();
    });

    test('a changed bridge_id ends a session dialled without one', () async {
      await connectReady(bridgeId: null);
      await expectOtherBridgeEndsSession();
    });
  });

  test('jsonEncode of challenge auth never contains the raw token', () {
    final msg = {
      'type': 'auth',
      'version': 2,
      'bridge_id': vectorBridgeId,
      'clientNonce': vectorClientNonce,
      'proof': vectorClientProof,
    };
    expect(jsonEncode(msg), isNot(contains(vectorToken)));
  });
}
