import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:wmr_ws/wmr_ws.dart';

/// In-process stand-in for `wmr_bridge`'s WebSocket server, protocol 1.
///
/// It listens on a real loopback socket and speaks real WebSocket frames, so
/// the tests exercise the code that runs against a Pi rather than a mocked
/// socket. Behaviour that the transport must handle (auth accepted, rejected
/// or ignored; `stream_active`; slow consumers) is configurable per server.
class FakePiServer {
  FakePiServer._(this._server, this._options);

  final HttpServer _server;
  final FakePiOptions _options;
  final List<WebSocket> _clients = [];
  final Map<WebSocket, String> _serverNonces = {};
  final List<Map<String, Object?>> messages = [];
  final List<String> rawMessages = [];
  final Completer<void> _connected = Completer<void>();

  int get port => _server.port;
  String get url => 'ws://127.0.0.1:$port/wmr';
  List<WebSocket> get clients => List.unmodifiable(_clients);
  String? get negotiatedProtocol =>
      _clients.isEmpty ? null : _clients.first.protocol;

  static Future<FakePiServer> start([FakePiOptions? options]) async {
    final opts = options ?? const FakePiOptions();
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final fake = FakePiServer._(server, opts);
    server.listen((request) async {
      if (request.uri.path != '/wmr') {
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
        return;
      }
      final ws = await WebSocketTransformer.upgrade(
        request,
        protocolSelector: (protocols) =>
            protocols.contains('wmr-wifi-v1') ? 'wmr-wifi-v1' : null,
        compression: CompressionOptions.compressionOff,
      );
      fake._clients.add(ws);
      ws.listen(
        (dynamic data) => fake._onMessage(ws, data),
        onDone: () {
          fake._clients.remove(ws);
          fake._serverNonces.remove(ws);
        },
        onError: (Object _) {
          fake._clients.remove(ws);
          fake._serverNonces.remove(ws);
        },
      );
      if (!fake._connected.isCompleted) fake._connected.complete();
      if (opts.sendHello) {
        final serverNonce = opts._serverNonceForConnection();
        if (serverNonce != null) {
          fake._serverNonces[ws] = serverNonce;
        }
        final hello = opts.helloJson(serverNonce: serverNonce);
        if (opts.helloDelay > Duration.zero) {
          Timer(opts.helloDelay, () => fake._sendTo(ws, jsonEncode(hello)));
        } else {
          fake._sendTo(ws, jsonEncode(hello));
        }
      }
    });
    return fake;
  }

  /// Completes when the first client socket has been upgraded.
  Future<void> get connected => _connected.future;

  void sendText(Map<String, Object?> message) {
    _broadcast(jsonEncode(message));
  }

  void sendTextJson(String text) {
    _broadcast(text);
  }

  void sendBinary(List<int> bytes) {
    _broadcast(Uint8List.fromList(bytes));
  }

  /// Writes [data] to every upgraded client that can still take it.
  ///
  /// A client may close while a frame it queued is still on its way: the tests
  /// dispose a transport at tearDown, `dart:io` still reports the socket
  /// `open`, and adding to it throws `Bad state: StreamSink is closed`. That is
  /// a dead client, not a protocol error, so the frame is dropped and the
  /// socket forgotten, as the daemon reaps a closed TCP connection.
  void _sendTo(WebSocket client, Object data) {
    if (client.readyState != WebSocket.open) return;
    try {
      client.add(data);
      // WebSocket.add throws StateError when the client closed mid-send.
      // ignore: avoid_catching_errors
    } on StateError {
      _clients.remove(client);
      _serverNonces.remove(client);
    }
  }

  void _broadcast(Object data) {
    for (final client in List<WebSocket>.of(_clients)) {
      _sendTo(client, data);
    }
  }

  /// Closes every client socket with [code].
  Future<void> closeClients([int code = 1000, String reason = '']) async {
    for (final client in List<WebSocket>.of(_clients)) {
      await client.close(code, reason);
    }
  }

  /// Stops listening and closes any client. Safe to call twice.
  Future<void> stop() async {
    await closeClients();
    await _server.close(force: true);
  }

  /// Replies to `ping` with `pong` unless cleared.
  ///
  /// A test that clears it models a half-open TCP peer: the socket stays open
  /// and writable, but nothing behind it answers.
  bool answerPings = true;

  void _onMessage(WebSocket ws, dynamic data) {
    if (data is! String) {
      _sendTo(ws, jsonEncode({'type': 'error', 'code': 'binary_not_accepted'}));
      return;
    }
    rawMessages.add(data);
    final decoded = jsonDecode(data);
    if (decoded is! Map<String, Object?>) return;
    messages.add(decoded);
    switch (decoded['type']) {
      case 'auth':
        _handleAuth(ws, decoded);
      case 'subscribe':
        final error = _options.subscribeError;
        if (error != null) {
          sendText({'type': 'error', 'code': error});
          return;
        }
        final stream = decoded['stream'];
        _activeStream = stream is String ? stream : null;
        sendText({
          'type': 'subscribed',
          'stream': stream,
          'recordSize': _options.recordSize,
          'batchMax': _options.batchMax,
          'fragmentCapacity': _options.fragmentCapacity,
        });
      case 'unsubscribe':
        _activeStream = null;
        sendText({'type': 'unsubscribed'});
      case 'status':
        sendText(_options.statusJson());
      case 'upgrade':
        if (!_options.sendUpgradeReply) return;
        final channel = decoded['channel'];
        if (channel != null &&
            (channel != 'prerelease' ||
                !(_options.upgradeCapable &&
                    _options.upgradePreReleaseCapable))) {
          // Mirrors the daemon: an unsupported channel is refused, it is not
          // silently treated as stable.
          sendText({
            'type': 'upgrade_status',
            'state': 'error',
            'code': 'unsupported_channel',
          });
          return;
        }
        if (!_options.upgradeCapable) {
          sendText({
            'type': 'upgrade_status',
            'state': 'error',
            'code': 'unavailable',
          });
          return;
        }
        sendText({
          'type': 'upgrade_status',
          'state': _options.upgradeState,
          if (_options.upgradeCode != null) 'code': _options.upgradeCode,
        });
      case 'ping':
        if (!answerPings) return;
        sendText({
          'type': 'pong',
          'id': decoded['id'],
          't': decoded['t'],
          'serverTimeUs': _options.serverTimeUs,
        });
      case 'close':
        unawaited(ws.close(1000, 'client asked'));
      default:
        sendText({'type': 'error', 'code': 'unknown_type'});
    }
  }

  void _handleAuth(WebSocket ws, Map<String, Object?> decoded) {
    switch (_options.authMode) {
      case FakeAuthMode.accept:
      case FakeAuthMode.oldBridge:
        final expected = _options.expectedToken;
        if (expected != null && decoded['token'] != expected) {
          _sendTo(ws, jsonEncode({'type': 'error', 'code': 'auth_failed'}));
          unawaited(ws.close(4401, 'auth_failed'));
          return;
        }
        _sendTo(ws, jsonEncode({'type': 'auth_ok'}));
      case FakeAuthMode.reject:
      case FakeAuthMode.challengeReject:
        _sendTo(ws, jsonEncode({'type': 'error', 'code': 'auth_failed'}));
        unawaited(ws.close(4401, 'auth_failed'));
      case FakeAuthMode.challengeCloseSocket:
        unawaited(ws.close(4401, 'auth_failed'));
      case FakeAuthMode.ignore:
        break;
      case FakeAuthMode.challengeMalformedNonce:
        // Client should never send auth after a malformed nonce; reject if it
        // somehow does.
        _sendTo(ws, jsonEncode({'type': 'error', 'code': 'auth_failed'}));
        unawaited(ws.close(4401, 'auth_failed'));
      case FakeAuthMode.challenge:
      case FakeAuthMode.challengeWrongServerProof:
      case FakeAuthMode.challengeNoProof:
      case FakeAuthMode.challengeNoVersion:
        final verified = _verifyClientChallenge(ws, decoded);
        if (verified == null) {
          _sendTo(ws, jsonEncode({'type': 'error', 'code': 'auth_failed'}));
          unawaited(ws.close(4401, 'auth_failed'));
          return;
        }
        final serverProof = computeWmrWsServerProof(
          token: verified.token,
          bridgeId: verified.bridgeId,
          clientNonce: verified.clientNonce,
          serverNonce: verified.serverNonce,
        );
        switch (_options.authMode) {
          case FakeAuthMode.challenge:
            _sendTo(
              ws,
              jsonEncode({
                'type': 'auth_ok',
                'version': wmrWsAuthProtocolVersion,
                'proof': serverProof,
              }),
            );
          case FakeAuthMode.challengeWrongServerProof:
            final flipped = serverProof.startsWith('0')
                ? '1${serverProof.substring(1)}'
                : '0${serverProof.substring(1)}';
            _sendTo(
              ws,
              jsonEncode({
                'type': 'auth_ok',
                'version': wmrWsAuthProtocolVersion,
                'proof': flipped,
              }),
            );
          case FakeAuthMode.challengeNoProof:
            _sendTo(
              ws,
              jsonEncode({
                'type': 'auth_ok',
                'version': wmrWsAuthProtocolVersion,
              }),
            );
          case FakeAuthMode.challengeNoVersion:
            _sendTo(ws, jsonEncode({'type': 'auth_ok', 'proof': serverProof}));
          default:
            break;
        }
        final trailingBinary = _options.sendBinaryAfterAuthOk;
        if (trailingBinary != null) {
          _sendTo(ws, Uint8List.fromList(trailingBinary));
        }
    }
  }

  ({String token, String bridgeId, String clientNonce, String serverNonce})?
  _verifyClientChallenge(WebSocket ws, Map<String, Object?> decoded) {
    final token = _options.expectedToken;
    final serverNonce = _serverNonces[ws];
    if (token == null ||
        token.isEmpty ||
        serverNonce == null ||
        !isValidWmrWsAuthNonce(serverNonce)) {
      return null;
    }
    if (decoded['version'] != wmrWsAuthProtocolVersion) return null;
    final bridgeId = decoded['bridge_id'];
    final clientNonce = decoded['clientNonce'];
    final proof = decoded['proof'];
    if (bridgeId is! String ||
        bridgeId.isEmpty ||
        bridgeId != _options.bridgeId) {
      return null;
    }
    if (clientNonce is! String || !isValidWmrWsAuthNonce(clientNonce)) {
      return null;
    }
    if (proof is! String || !isValidWmrWsAuthNonce(proof)) return null;
    final expected = computeWmrWsClientProof(
      token: token,
      bridgeId: bridgeId,
      serverNonce: serverNonce,
      clientNonce: clientNonce,
    );
    if (!constantTimeEquals(proof, expected)) return null;
    return (
      token: token,
      bridgeId: bridgeId,
      clientNonce: clientNonce,
      serverNonce: serverNonce,
    );
  }

  String? _activeStream;
  String? get activeStream => _activeStream;

  /// Messages of one type, oldest first.
  List<Map<String, Object?>> messagesOfType(String type) =>
      messages.where((m) => m['type'] == type).toList();
}

enum FakeAuthMode {
  accept,
  reject,
  ignore,
  oldBridge,
  challenge,
  challengeWrongServerProof,
  challengeNoProof,
  challengeNoVersion,
  challengeMalformedNonce,
  challengeReject,
  challengeCloseSocket,
}

class FakePiOptions {
  const FakePiOptions({
    this.authRequired = false,
    this.authMode = FakeAuthMode.accept,
    this.expectedToken,
    this.helloAuthMode,
    this.helloAuthNonce,
    this.includeNullAuthNonce = false,
    this.sendBinaryAfterAuthOk,
    this.sendHello = true,
    this.helloDelay = Duration.zero,
    this.version = '0.1.0-test',
    this.hostname = 'fake-pi',
    this.device = 'wmr-pi',
    this.bridgeId = '',
    this.streams = const ['raw', 'decoded', 'batched'],
    this.recordSize = 56,
    this.batchMax = 9,
    this.fragmentCapacity = 244,
    this.upgradeCapable = true,
    this.upgradePreReleaseCapable = true,
    this.upgradeState = 'started',
    this.upgradeCode,
    this.sendUpgradeReply = true,
    this.subscribeError,
    this.serverTimeUs = 123456789,
    this.statusHands = 2,
  });

  final bool authRequired;
  final FakeAuthMode authMode;

  /// Shared token verified by challenge modes (and optionally legacy modes).
  final String? expectedToken;

  /// Optional explicit `hello.authMode` override (e.g. `"token"` or unknown).
  final String? helloAuthMode;

  /// Optional explicit `hello.authNonce` (for fixed vectors or malformed tests).
  final String? helloAuthNonce;

  /// When true, emits `"authNonce": null` in `hello`.
  final bool includeNullAuthNonce;

  /// Optional binary payload sent immediately after `auth_ok`.
  final List<int>? sendBinaryAfterAuthOk;

  final bool sendHello;
  final Duration helloDelay;
  final String version;
  final String hostname;
  final String device;
  final String bridgeId;
  final List<String> streams;
  final int recordSize;
  final int batchMax;
  final int fragmentCapacity;
  final bool upgradeCapable;
  final bool upgradePreReleaseCapable;
  final String upgradeState;
  final String? upgradeCode;

  /// When false, an upgrade request is accepted but never answered, as when
  /// the daemon restarts for the install before it can reply.
  final bool sendUpgradeReply;

  /// When set, every subscribe is answered with this error code.
  final String? subscribeError;
  final int serverTimeUs;
  final int statusHands;

  bool get _isChallengeMode =>
      authMode == FakeAuthMode.challenge ||
      authMode == FakeAuthMode.challengeWrongServerProof ||
      authMode == FakeAuthMode.challengeNoProof ||
      authMode == FakeAuthMode.challengeNoVersion ||
      authMode == FakeAuthMode.challengeMalformedNonce ||
      authMode == FakeAuthMode.challengeReject ||
      authMode == FakeAuthMode.challengeCloseSocket;

  String? _serverNonceForConnection() {
    if (helloAuthNonce != null) return helloAuthNonce;
    if (authMode == FakeAuthMode.challengeMalformedNonce) {
      return 'NOT-VALID-HEX-NONCE';
    }
    if (_isChallengeMode && !includeNullAuthNonce) {
      return generateWmrWsAuthNonce();
    }
    return null;
  }

  Map<String, Object?> helloJson({String? serverNonce}) {
    final effectiveAuthMode =
        helloAuthMode ??
        (_isChallengeMode
            ? wmrWsAuthModeChallenge
            : (authMode == FakeAuthMode.oldBridge ? wmrWsAuthModeToken : null));
    final effectiveNonce = serverNonce ?? helloAuthNonce;
    return {
      'type': 'hello',
      'protocol': 1,
      'transport': 'wifi',
      'device': device,
      if (bridgeId.isNotEmpty) 'bridge_id': bridgeId,
      'version': version,
      'hostname': hostname,
      'authRequired': authRequired,
      'authMode': ?effectiveAuthMode,
      if (includeNullAuthNonce)
        'authNonce': null
      else
        'authNonce': ?effectiveNonce,
      'upgradeCapable': upgradeCapable,
      'upgradePreReleaseCapable': upgradePreReleaseCapable,
      'streams': streams,
      'recordSize': recordSize,
      'batchMax': batchMax,
      'fragmentCapacity': fragmentCapacity,
    };
  }

  Map<String, Object?> statusJson() => {
    'type': 'status',
    'uptimeS': 1.5,
    'hostTimeUs': serverTimeUs,
    'hands': [
      for (var hand = 0; hand < statusHands; hand++)
        {
          'hand': hand == 0 ? 'LEFT' : 'RIGHT',
          'connected': true,
          'address': 'AA:BB:CC:DD:EE:0$hand',
          'reports': 100 + hand,
          'decoded': 90 + hand,
          'errors': 0,
          'delivered': 90 + hand,
          'dropped': hand,
          'sequence': 100 + hand,
          'lastRxAgeMs': 6.2,
        },
    ],
    'clients': 1,
    'subscribed': 1,
    'dropped': 3,
    'batches': 42,
  };
}
