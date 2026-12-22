/// Challenge-response authentication helpers for `WmrWsTransport`.
///
/// Implements section P6 of WMR_Bridge `docs/PROTOCOL.md` and "Pi
/// challenge-response authentication" of `docs/SECURITY.md`. The shared token
/// is used only as the HMAC-SHA256 key and never crosses the wire in a
/// challenge exchange.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';

/// Length of an encoded 32-byte nonce or SHA-256 hex digest.
const int wmrWsAuthHexLength = 64;

/// Returns true when [value] is exactly 64 lowercase hexadecimal characters
/// (`[0-9a-f]{64}`), representing 32 bytes.
bool isValidWmrWsAuthNonce(String value) {
  if (value.length != wmrWsAuthHexLength) return false;
  for (var i = 0; i < value.length; i++) {
    final c = value.codeUnitAt(i);
    final isDigit = c >= 0x30 && c <= 0x39;
    final isLowerHex = c >= 0x61 && c <= 0x66;
    if (!isDigit && !isLowerHex) return false;
  }
  return true;
}

/// Generates a fresh 32-byte nonce encoded as 64 lowercase hex characters
/// using [random] (defaults to [Random.secure]).
String generateWmrWsAuthNonce([Random? random]) {
  final source = random ?? Random.secure();
  final buffer = StringBuffer();
  for (var i = 0; i < 32; i++) {
    final byte = source.nextInt(256);
    buffer.write(byte.toRadixString(16).padLeft(2, '0'));
  }
  return buffer.toString();
}

/// Computes the client HMAC-SHA256 proof for the v2 challenge-response
/// handshake:
/// `HMAC-SHA256(token, "WMR-AUTH-V1 client\n" + bridgeId + "\n" + serverNonce + "\n" + clientNonce)`.
String computeWmrWsClientProof({
  required String token,
  required String bridgeId,
  required String serverNonce,
  required String clientNonce,
}) {
  final hmac = Hmac(sha256, utf8.encode(token));
  final transcript =
      'WMR-AUTH-V1 client\n$bridgeId\n$serverNonce\n$clientNonce';
  return hmac.convert(utf8.encode(transcript)).toString();
}

/// Computes the server HMAC-SHA256 proof for the v2 challenge-response
/// handshake:
/// `HMAC-SHA256(token, "WMR-AUTH-V1 server\n" + bridgeId + "\n" + clientNonce + "\n" + serverNonce)`.
String computeWmrWsServerProof({
  required String token,
  required String bridgeId,
  required String clientNonce,
  required String serverNonce,
}) {
  final hmac = Hmac(sha256, utf8.encode(token));
  final transcript =
      'WMR-AUTH-V1 server\n$bridgeId\n$clientNonce\n$serverNonce';
  return hmac.convert(utf8.encode(transcript)).toString();
}

/// Compares two strings without early exit on byte differences.
bool constantTimeEquals(String a, String b) {
  final aBytes = utf8.encode(a);
  final bBytes = utf8.encode(b);
  var diff = aBytes.length ^ bBytes.length;
  final maxLen = aBytes.length > bBytes.length ? aBytes.length : bBytes.length;
  for (var i = 0; i < maxLen; i++) {
    final av = i < aBytes.length ? aBytes[i] : 0;
    final bv = i < bBytes.length ? bBytes[i] : 0;
    diff |= av ^ bv;
  }
  return diff == 0;
}

/// Returns true when [host] refers to the local loopback interface:
/// `127.0.0.0/8`, `::1`, or `localhost`.
bool isLoopbackHost(String host) {
  final normalized = normalizeWmrWsHost(host);
  if (normalized == 'localhost' || normalized == 'localhost.') return true;
  final address = InternetAddress.tryParse(normalized);
  if (address == null) return false;
  if (address.type == InternetAddressType.IPv4) {
    return address.rawAddress[0] == 127;
  }
  if (address.type == InternetAddressType.IPv6) {
    return address.isLoopback;
  }
  return false;
}

/// Normalizes a host string (trims whitespace, strips optional IPv6 brackets,
/// and lowercases) for loopback checks and host:port key matching.
String normalizeWmrWsHost(String host) {
  var value = host.trim().toLowerCase();
  if (value.startsWith('[') && value.endsWith(']') && value.length >= 2) {
    value = value.substring(1, value.length - 1);
  }
  return value;
}
