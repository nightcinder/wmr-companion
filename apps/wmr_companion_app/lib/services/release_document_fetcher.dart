import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// Fetches a GitHub release document, or null when the request was not a 200.
///
/// When [timeout] is supplied it bounds the whole request, including reading
/// the body. On expiry the HTTP client is aborted and a [TimeoutException] is
/// thrown so callers can supply their own error type.
Future<String?> fetchReleaseDocument(Uri uri, {Duration? timeout}) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 4);
  try {
    final requestFuture = () async {
      final request = await client.getUrl(uri);
      // GitHub rejects API requests that do not identify a client.
      request.headers.set(HttpHeaders.userAgentHeader, 'wmr-companion');
      final response = await request.close();
      if (response.statusCode != HttpStatus.ok) return null;
      return await utf8.decoder.bind(response).join();
    }();
    if (timeout == null) return await requestFuture;
    return await requestFuture.timeout(
      timeout,
      onTimeout: () {
        // Closing the client aborts a connection that has accepted but is
        // stalled before headers or partway through the body.
        client.close(force: true);
        throw TimeoutException(
          'Timed out downloading the release document.',
          timeout,
        );
      },
    );
  } finally {
    client.close(force: true);
  }
}
