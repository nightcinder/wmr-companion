/// Errors raised before or outside a notification stream.
///
/// A failed *subscription* is not raised here: it is delivered as
/// [BleStreamException] on the stream returned by
/// `BleTransport.subscribe`, exactly as on BLE.
library;

/// The socket, handshake or control protocol failed. The transport is left
/// disconnected; call `connect()` again.
class WmrWsException implements Exception {
  const WmrWsException(this.message, {this.cause});

  final String message;
  final Object? cause;

  @override
  String toString() => cause == null
      ? 'WmrWsException: $message'
      : 'WmrWsException: $message ($cause)';
}

/// `hello` was missing, malformed, or announced a protocol this client does
/// not implement.
class WmrWsHandshakeException extends WmrWsException {
  const WmrWsHandshakeException(super.message, {super.cause});

  @override
  String toString() => 'WmrWsHandshakeException: $message';
}

/// Why authentication did not complete.
enum WmrWsAuthFailure {
  /// No token is configured for the endpoint, but the daemon requires one.
  noToken,

  /// The daemon answered `{"type":"error","code":"auth_failed"}` or closed
  /// with 4401.
  rejected,

  /// No answer arrived before the auth timeout. The daemon also closes with
  /// 4401 after five seconds; this is the local deadline.
  timeout,

  /// The bridge did not offer challenge-response authentication over a
  /// non-loopback plaintext link without explicit one-shot consent, so the
  /// client refused to send the token.
  unverifiedBridge,

  /// The bridge answered `auth_ok` during a challenge exchange without
  /// `version: 2` or without the valid HMAC-SHA256 server proof.
  serverProofInvalid,
}

/// Authentication failed; `connect()` throws this instead of returning a
/// half-open session.
class WmrWsAuthException extends WmrWsException {
  const WmrWsAuthException(
    this.failure,
    String message, {
    this.usedChallenge = false,
    this.host,
    this.port,
    this.bridgeId,
    super.cause,
  }) : super(message);

  final WmrWsAuthFailure failure;

  /// Whether the failed authentication exchange used v2 challenge-response
  /// rather than the legacy plaintext bearer-token message.
  final bool usedChallenge;

  /// Host of the endpoint that failed authentication, when known.
  final String? host;

  /// Port of the endpoint that failed authentication, when known.
  final int? port;

  /// Bridge id reported in `hello` or configured on the endpoint, when known.
  final String? bridgeId;

  /// Whether this failure means the bridge could not prove its identity
  /// (no challenge offered, or invalid/missing server proof).
  bool get isIdentityFailure =>
      failure == WmrWsAuthFailure.unverifiedBridge ||
      failure == WmrWsAuthFailure.serverProofInvalid;

  @override
  String toString() => 'WmrWsAuthException(${failure.name}): $message';
}

int _connectErrorPriority(Object error) {
  if (error is WmrWsAuthException) {
    if (error.isIdentityFailure) return 3;
    if (error.failure != WmrWsAuthFailure.timeout) return 2;
    return 0;
  }
  if (error is WmrWsHandshakeException) return 1;
  return 0;
}

/// Whether [next] should replace [current] as the error reported after dialing
/// several hosts or candidates.
///
/// Identity failures outrank other authentication refusals, which outrank
/// handshake errors, which outrank timeouts and connection errors. On a tie
/// the first error is kept, except in the lowest group, where the latest wins.
bool shouldReplaceWmrWsConnectError(Object? current, Object next) {
  if (current == null) return true;
  final currentPriority = _connectErrorPriority(current);
  final nextPriority = _connectErrorPriority(next);
  if (nextPriority > currentPriority) return true;
  if (nextPriority < currentPriority) return false;
  return currentPriority == 0;
}

/// A control message was refused with `{"type":"error","code":...}`.
class WmrWsControlException extends WmrWsException {
  const WmrWsControlException(this.code, String message, {super.cause})
    : super(message);

  /// Protocol error code, e.g. `stream_active`, `bad_stream`, `bad_json`,
  /// `unknown_type`, `binary_not_accepted`.
  final String code;

  @override
  String toString() => 'WmrWsControlException($code): $message';
}

/// The peer stopped answering the transport's liveness probes.
///
/// A TCP socket in a half-open state accepts writes and reports no error, so
/// only an unanswered application-level `ping` distinguishes it from an idle
/// link. The transport closes the socket and reports `disconnected`.
class WmrWsLivenessException extends WmrWsException {
  const WmrWsLivenessException(super.message, {super.cause});

  @override
  String toString() => 'WmrWsLivenessException: $message';
}

/// The socket closed while it was needed.
class WmrWsClosedException extends WmrWsException {
  const WmrWsClosedException(
    super.message, {
    this.closeCode,
    this.closeReason,
    super.cause,
  });

  final int? closeCode;
  final String? closeReason;

  @override
  String toString() =>
      'WmrWsClosedException: $message'
      '${closeCode == null ? '' : ' (code $closeCode'
                '${closeReason == null || closeReason!.isEmpty ? '' : ', $closeReason'}'
                ')'}';
}

/// The daemon does not implement this GATT characteristic.
///
/// FF13 (calibration) is the documented case: the Pi daemon has no equivalent,
/// so reading or writing it fails here rather than pretending.
class WmrWsUnsupportedException extends UnsupportedError {
  WmrWsUnsupportedException(super.message);
}
