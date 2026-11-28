import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'imu_log_recorder.dart';

/// Writes chunks to a file through an [IOSink].
///
/// A flush is started after 64 KiB is written since the last flush, or 250 ms
/// after the first unflushed chunk (a one-shot timer), whichever comes first.
/// Writes are refused, and the chunk is dropped, while more than
/// [maxOutstandingBytes] are not yet flushed. The first I/O error is kept in
/// [error] and every later chunk is refused.
class ImuLogFileSink implements ImuLogSink {
  ImuLogFileSink(
    File file, {
    this.flushBytes = 64 * 1024,
    this.flushDelay = const Duration(milliseconds: 250),
    this.maxOutstandingBytes = 4 * 1024 * 1024,
  }) : _sink = file.openWrite();

  final IOSink _sink;
  final int flushBytes;
  final Duration flushDelay;
  final int maxOutstandingBytes;

  /// Accepted bytes not yet confirmed flushed.
  int _outstanding = 0;

  /// Accepted bytes not yet claimed by a flush. Each flush claims these
  /// once, so the flushes together subtract exactly what was accepted.
  int _unclaimed = 0;
  int _sinceFlush = 0;
  Timer? _timer;
  Object? _error;
  bool _closed = false;

  /// Flushes run one after another, so each completes in order.
  Future<void> _flushChain = Future<void>.value();

  /// The first write or flush error, or null.
  Object? get error => _error;

  /// Bytes accepted but not yet confirmed flushed.
  int get outstandingBytes => _outstanding;

  @override
  bool add(Uint8List chunk) {
    if (_closed || _error != null) return false;
    if (_outstanding + chunk.length > maxOutstandingBytes) return false;
    try {
      _sink.add(chunk);
    } on Object catch (e) {
      _error = e;
      return false;
    }
    _outstanding += chunk.length;
    _unclaimed += chunk.length;
    _sinceFlush += chunk.length;
    if (_sinceFlush >= flushBytes) {
      _flushNow();
    } else {
      _timer ??= Timer(flushDelay, _flushNow);
    }
    return true;
  }

  void _flushNow() {
    _timer?.cancel();
    _timer = null;
    _sinceFlush = 0;
    final claimed = _unclaimed;
    _unclaimed = 0;
    _flushChain = _flushChain.then<void>((_) async {
      try {
        await _sink.flush();
        _outstanding -= claimed;
      } on Object catch (e) {
        _error ??= e;
      }
    });
  }

  /// Flushes everything, then closes the file.
  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _timer?.cancel();
    _timer = null;
    _flushNow();
    await _flushChain;
    try {
      await _sink.close();
    } on Object catch (e) {
      _error ??= e;
    }
  }
}

/// A saved raw IMU log (`.wmrimu`).
class SavedImuLog {
  const SavedImuLog(this.path, this.bytes, this.modified);

  final String path;
  final int bytes;
  final DateTime modified;

  String get name => path.split(RegExp(r'[\\/]')).last;
}

/// Raw IMU logs in one directory (`imu/` under the app documents directory in
/// the app).
class ImuLogStore {
  ImuLogStore(this.directory);

  final Directory directory;

  static final RegExp _fileName = RegExp(r'^imu-\d{8}-\d{6}-\d{3}\.wmrimu$');

  static String fileName(DateTime t, {int segment = 0}) {
    String two(int v) => v.toString().padLeft(2, '0');
    final seg = segment.toString().padLeft(3, '0');
    return 'imu-${t.year}${two(t.month)}${two(t.day)}-'
        '${two(t.hour)}${two(t.minute)}${two(t.second)}-$seg.wmrimu';
  }

  /// Creates a new segment file path without overwriting an existing one.
  File newFile(DateTime now, {int segment = 0}) {
    directory.createSync(recursive: true);
    final sep = Platform.pathSeparator;
    var seg = segment;
    while (true) {
      final candidate = File(
        '${directory.path}$sep${fileName(now, segment: seg)}',
      );
      if (!candidate.existsSync()) return candidate;
      seg++;
    }
  }

  /// Newest first.
  List<SavedImuLog> list() {
    if (!directory.existsSync()) return const [];
    final out = <SavedImuLog>[];
    for (final e in directory.listSync()) {
      if (e is! File) continue;
      final name = e.uri.pathSegments.last;
      if (!_fileName.hasMatch(name)) continue;
      final stat = e.statSync();
      out.add(SavedImuLog(e.path, stat.size, stat.modified));
    }
    out.sort((a, b) => b.modified.compareTo(a.modified));
    return out;
  }
}
