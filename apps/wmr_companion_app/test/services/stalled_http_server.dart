import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// A loopback HTTP server whose handler can hold a response open until
/// [close], simulating a server that accepted the request and stalled before
/// headers or partway through the body.
class StalledHttpServer {
  StalledHttpServer._(this._server, this._release);

  final HttpServer _server;
  final Completer<void> _release;

  int get port => _server.port;

  Uri uri(String path) => Uri.parse('http://127.0.0.1:$port$path');

  /// Starts the server and registers [close] as a test teardown.
  ///
  /// [handler] receives the request and a future that completes when the test
  /// tears down, so it can hold a stalled response open without leaking a
  /// pending timer.
  static Future<StalledHttpServer> start(
    Future<void> Function(HttpRequest request, Future<void> release) handler,
  ) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final release = Completer<void>();
    final result = StalledHttpServer._(server, release);
    server.listen((request) async {
      try {
        await handler(request, release.future);
      } catch (_) {
        // Closing the server can break a held response. Tests only care that
        // the client gave up before that.
      }
    });
    addTearDown(result.close);
    return result;
  }

  Future<void> close() async {
    if (!_release.isCompleted) _release.complete();
    await _server.close(force: true);
  }
}
