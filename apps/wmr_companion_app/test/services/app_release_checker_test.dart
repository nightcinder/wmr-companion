import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wmr_companion_app/services/app_release_checker.dart';

import 'stalled_http_server.dart';

const _apkName = 'wmr-companion-0.3.25-unified-arm64-v8a.apk';
const _tag = 'v0.3.25';
const _apkUrl =
    'https://github.com/nightcinder/wmr-companion/releases/download/'
    '$_tag/$_apkName';
const _sumsUrl =
    'https://github.com/nightcinder/wmr-companion/releases/download/'
    '$_tag/SHA256SUMS';

final _apkBytes = Uint8List.fromList(List.generate(4096, (i) => i % 251));
final _apkDigest = sha256.convert(_apkBytes).toString();

String _releaseDocument({
  String tag = _tag,
  bool apk = true,
  bool sums = true,
  String apkUrl = _apkUrl,
  String? apkName = _apkName,
}) {
  return jsonEncode({
    'tag_name': tag,
    'assets': [
      if (apk) {'name': apkName, 'browser_download_url': apkUrl},
      if (sums) {'name': 'SHA256SUMS', 'browser_download_url': _sumsUrl},
    ],
  });
}

Directory _updateDirectory(Directory temp) =>
    Directory('${temp.path}/wmr-companion-update');

AppRelease _localRelease(StalledHttpServer server) {
  final template = AppRelease.parse(_releaseDocument())!;
  return AppRelease(
    version: template.version,
    tagName: template.tagName,
    apkName: template.apkName,
    apkUrl: server.uri('/apk'),
    checksumUrl: server.uri('/SHA256SUMS'),
  );
}

void main() {
  late Directory temp;
  late Map<String, String?> responses;
  late int fetches;
  late DateTime now;

  AppReleaseChecker checker() => AppReleaseChecker(
    fetch: (uri) async {
      fetches++;
      return responses[uri.toString()];
    },
    download: (uri, destination) async => destination.writeAsBytes(_apkBytes),
    tempDirectory: () async => temp,
    clock: () => now,
  );

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('app_release_checker_test');
    responses = {};
    fetches = 0;
    now = DateTime.utc(2026, 11, 13, 12);
    responses[appLatestReleaseUrl] = _releaseDocument();
    responses[_sumsUrl] = '${'0' * 64}  other.apk\n$_apkDigest  *$_apkName\n';
  });

  tearDown(() async {
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  group('AppRelease.parse', () {
    test('reads the tag, unified APK and checksum asset', () {
      final release = AppRelease.parse(_releaseDocument());

      expect(release, isNotNull);
      expect(release!.tagName, _tag);
      expect(release.version.major, 0);
      expect(release.version.minor, 3);
      expect(release.version.patch, 25);
      expect(release.apkName, _apkName);
      expect(release.apkUrl.toString(), _apkUrl);
      expect(release.checksumUrl.toString(), _sumsUrl);
    });

    test('fails closed without the unified arm64-v8a APK', () {
      expect(AppRelease.parse(_releaseDocument(apk: false)), isNull);
    });

    test('fails closed without SHA256SUMS', () {
      expect(AppRelease.parse(_releaseDocument(sums: false)), isNull);
    });

    test('fails closed on an APK for another ABI', () {
      expect(
        AppRelease.parse(
          _releaseDocument(
            apkName: 'wmr-companion-0.3.25-viture-arm64-v8a.apk',
          ),
        ),
        isNull,
      );
    });

    test('fails closed when two unified APKs make the choice ambiguous', () {
      final document = jsonDecode(_releaseDocument()) as Map<String, Object?>;
      (document['assets'] as List).add({
        'name': 'wmr-companion-0.3.25-unified-arm64-v8a.apk',
        'browser_download_url': _apkUrl,
      });

      expect(AppRelease.parse(jsonEncode(document)), isNull);
    });

    test('fails closed on a non-https asset URL', () {
      expect(
        AppRelease.parse(
          _releaseDocument(apkUrl: _apkUrl.replaceFirst('https://', 'http://')),
        ),
        isNull,
      );
    });

    test('fails closed on a malformed tag or document', () {
      expect(AppRelease.parse(_releaseDocument(tag: 'nightly')), isNull);
      expect(AppRelease.parse('not json'), isNull);
      expect(AppRelease.parse('[]'), isNull);
    });
  });

  group('AppReleaseChecker.latest', () {
    test('returns the parsed release', () async {
      final release = await checker().latest();

      expect(release?.version.patch, 25);
    });

    test('serves repeat calls from the cache until it expires', () async {
      final subject = checker();

      await subject.latest();
      await subject.latest();
      expect(fetches, 1);

      now = now.add(const Duration(hours: 2));
      await subject.latest();
      expect(fetches, 2);
    });

    test(
      'returns null instead of throwing when GitHub is unreachable',
      () async {
        final subject = AppReleaseChecker(
          fetch: (uri) async => throw const SocketException('offline'),
          tempDirectory: () async => temp,
        );

        expect(await subject.latest(), isNull);
      },
    );

    test('returns null when the response is not 200', () async {
      responses[appLatestReleaseUrl] = null;

      expect(await checker().latest(), isNull);
    });

    test('returns null for a release missing SHA256SUMS', () async {
      responses[appLatestReleaseUrl] = _releaseDocument(sums: false);

      expect(await checker().latest(), isNull);
    });

    test('reads the release over HTTP from the configured endpoint', () async {
      final server = await StalledHttpServer.start((request, release) async {
        request.response
          ..statusCode = HttpStatus.ok
          ..write(_releaseDocument());
        await request.response.close();
      });
      final subject = AppReleaseChecker(
        latestReleaseUri: server.uri('/releases/latest'),
        tempDirectory: () async => temp,
      );

      final release = await subject.latest();

      expect(release?.tagName, _tag);
    });

    test('returns null within the fetch timeout when headers stall', () async {
      final server = await StalledHttpServer.start((request, release) async {
        await release;
      });
      final subject = AppReleaseChecker(
        latestReleaseUri: server.uri('/releases/latest'),
        fetchTimeout: const Duration(milliseconds: 150),
        tempDirectory: () async => temp,
      );

      final stopwatch = Stopwatch()..start();
      final release = await subject.latest().timeout(
        const Duration(seconds: 2),
      );
      stopwatch.stop();

      expect(release, isNull);
      expect(stopwatch.elapsed, lessThan(const Duration(seconds: 2)));
    });
  });

  group('AppReleaseChecker.downloadVerified', () {
    test('writes the APK and accepts a matching digest', () async {
      final release = (await checker().latest())!;

      final file = await checker().downloadVerified(release);

      expect(await file.exists(), isTrue);
      expect(file.path, endsWith('/$_apkName'));
      expect(await file.readAsBytes(), _apkBytes);
      expect(await file.parent.list().length, 1);
    });

    test('fails closed and deletes the APK on a digest mismatch', () async {
      responses[_sumsUrl] = '${'1' * 64}  $_apkName\n';
      final release = (await checker().latest())!;

      await expectLater(
        checker().downloadVerified(release),
        throwsA(isA<AppReleaseException>()),
      );
      final directory = Directory('${temp.path}/wmr-companion-update');
      expect(await directory.list().toList(), isEmpty);
    });

    test('fails closed when SHA256SUMS has no entry for the APK', () async {
      responses[_sumsUrl] = '${'1' * 64}  some-other.apk\n';
      final release = (await checker().latest())!;

      await expectLater(
        checker().downloadVerified(release),
        throwsA(isA<AppReleaseException>()),
      );
      expect(
        await Directory('${temp.path}/wmr-companion-update').list().toList(),
        isEmpty,
      );
    });

    test('fails closed when SHA256SUMS cannot be downloaded', () async {
      final release = (await checker().latest())!;
      responses[_sumsUrl] = null;

      await expectLater(
        checker().downloadVerified(release),
        throwsA(isA<AppReleaseException>()),
      );
    });

    test('downloads and verifies a complete APK from HTTP', () async {
      final server = await StalledHttpServer.start((request, release) async {
        if (request.uri.path == '/apk') {
          request.response
            ..statusCode = HttpStatus.ok
            ..contentLength = _apkBytes.length
            ..add(_apkBytes);
        } else if (request.uri.path == '/SHA256SUMS') {
          request.response
            ..statusCode = HttpStatus.ok
            ..write('$_apkDigest  *$_apkName\n');
        } else {
          request.response.statusCode = HttpStatus.notFound;
        }
        await request.response.close();
      });
      final release = _localRelease(server);
      final subject = AppReleaseChecker(tempDirectory: () async => temp);
      String? installed;

      final file = await subject
          .downloadAndInstall(release, (path) async => installed = path)
          .timeout(const Duration(seconds: 2));

      expect(await file.readAsBytes(), _apkBytes);
      expect(installed, file.path);
    });

    test('deletes the partial APK when headers stall', () async {
      final server = await StalledHttpServer.start((request, release) async {
        await release;
      });
      final subject = AppReleaseChecker(
        tempDirectory: () async => temp,
        fetchTimeout: const Duration(seconds: 1),
        downloadHeaderTimeout: const Duration(milliseconds: 150),
        downloadStallTimeout: const Duration(seconds: 1),
      );
      var installs = 0;

      final stopwatch = Stopwatch()..start();
      await expectLater(
        subject.downloadAndInstall(
          _localRelease(server),
          (path) async => installs++,
        ),
        throwsA(
          isA<AppReleaseException>().having(
            (error) => error.message,
            'message',
            contains('Timed out'),
          ),
        ),
      ).timeout(const Duration(seconds: 2));
      stopwatch.stop();

      expect(stopwatch.elapsed, lessThan(const Duration(seconds: 2)));
      expect(installs, 0);
      expect(await _updateDirectory(temp).list().toList(), isEmpty);
    });

    test('deletes the partial APK when the body stalls', () async {
      final server = await StalledHttpServer.start((request, release) async {
        if (request.uri.path == '/apk') {
          request.response
            ..statusCode = HttpStatus.ok
            ..bufferOutput = false
            ..contentLength = _apkBytes.length
            ..add(_apkBytes.sublist(0, 1024));
          await request.response.flush();
        }
        await release;
      });
      final subject = AppReleaseChecker(
        tempDirectory: () async => temp,
        fetchTimeout: const Duration(seconds: 1),
        downloadHeaderTimeout: const Duration(seconds: 1),
        downloadStallTimeout: const Duration(milliseconds: 150),
      );
      var installs = 0;

      final stopwatch = Stopwatch()..start();
      await expectLater(
        subject.downloadAndInstall(
          _localRelease(server),
          (path) async => installs++,
        ),
        throwsA(
          isA<AppReleaseException>().having(
            (error) => error.message,
            'message',
            contains('Timed out'),
          ),
        ),
      ).timeout(const Duration(seconds: 2));
      stopwatch.stop();

      expect(stopwatch.elapsed, lessThan(const Duration(seconds: 2)));
      expect(installs, 0);
      expect(await _updateDirectory(temp).list().toList(), isEmpty);
    });

    test(
      'a write failure aborts the download promptly and reaches the caller',
      () async {
        final directory = _updateDirectory(temp);
        await directory.create(recursive: true);
        final destination =
            '${directory.path}${Platform.pathSeparator}$_apkName';
        await Link(destination).create('/dev/full');
        const chunks = 64;
        const chunkSize = 4096;
        var sent = 0;
        final server = await StalledHttpServer.start((request, release) async {
          if (request.uri.path == '/apk') {
            request.response
              ..statusCode = HttpStatus.ok
              ..bufferOutput = false
              ..contentLength = chunks * chunkSize;
            final chunk = List<int>.filled(chunkSize, 0x41);
            for (var i = 0; i < chunks; i++) {
              request.response.add(chunk);
              await request.response.flush();
              sent++;
              await Future<void>.delayed(const Duration(milliseconds: 20));
            }
            await request.response.close();
            return;
          }
          if (request.uri.path == '/SHA256SUMS') {
            request.response
              ..statusCode = HttpStatus.ok
              ..write('$_apkDigest  *$_apkName\n');
            await request.response.close();
            return;
          }
          request.response.statusCode = HttpStatus.notFound;
          await request.response.close();
        });
        final subject = AppReleaseChecker(
          tempDirectory: () async => temp,
          fetchTimeout: const Duration(seconds: 1),
          downloadHeaderTimeout: const Duration(seconds: 1),
          downloadStallTimeout: const Duration(seconds: 1),
        );

        final stopwatch = Stopwatch()..start();
        await expectLater(
          subject.downloadVerified(_localRelease(server)),
          throwsA(
            isA<FileSystemException>().having(
              (error) => error.osError?.errorCode,
              'osError.errorCode',
              28,
            ),
          ),
        ).timeout(const Duration(seconds: 2));
        stopwatch.stop();
        await Future<void>.delayed(const Duration(milliseconds: 200));

        expect(stopwatch.elapsed, lessThan(const Duration(seconds: 1)));
        expect(sent, lessThan(chunks));
        expect(await directory.list().toList(), isEmpty);
      },
      skip: !Platform.isLinux || !File('/dev/full').existsSync(),
    );

    test(
      'a slow but progressing APK download survives past the stall timeout',
      () async {
        final chunkSize = _apkBytes.length ~/ 8;
        final server = await StalledHttpServer.start((request, release) async {
          if (request.uri.path == '/apk') {
            request.response
              ..statusCode = HttpStatus.ok
              ..bufferOutput = false
              ..contentLength = _apkBytes.length;
            for (var i = 0; i < 8; i++) {
              final start = i * chunkSize;
              final end = i == 7 ? _apkBytes.length : start + chunkSize;
              request.response.add(_apkBytes.sublist(start, end));
              await request.response.flush();
              if (i < 7) {
                await Future<void>.delayed(const Duration(milliseconds: 50));
              }
            }
            await request.response.close();
            return;
          }
          if (request.uri.path == '/SHA256SUMS') {
            request.response
              ..statusCode = HttpStatus.ok
              ..write('$_apkDigest  *$_apkName\n');
            await request.response.close();
            return;
          }
          request.response.statusCode = HttpStatus.notFound;
          await request.response.close();
        });
        final subject = AppReleaseChecker(
          tempDirectory: () async => temp,
          downloadHeaderTimeout: const Duration(seconds: 1),
          downloadStallTimeout: const Duration(milliseconds: 250),
        );

        final stopwatch = Stopwatch()..start();
        final file = await subject
            .downloadAndInstall(_localRelease(server), (path) async {})
            .timeout(const Duration(seconds: 3));
        stopwatch.stop();

        expect(
          stopwatch.elapsed,
          greaterThan(const Duration(milliseconds: 250)),
        );
        expect(await file.readAsBytes(), _apkBytes);
      },
    );

    test('deletes the APK when the checksum fetch times out', () async {
      final server = await StalledHttpServer.start((request, release) async {
        if (request.uri.path == '/apk') {
          request.response
            ..statusCode = HttpStatus.ok
            ..contentLength = _apkBytes.length
            ..add(_apkBytes);
          await request.response.close();
          return;
        }
        await release;
      });
      final subject = AppReleaseChecker(
        tempDirectory: () async => temp,
        fetchTimeout: const Duration(milliseconds: 150),
      );

      await expectLater(
        subject.downloadAndInstall(_localRelease(server), (path) async {}),
        throwsA(
          isA<AppReleaseException>().having(
            (error) => error.message,
            'message',
            contains('Timed out'),
          ),
        ),
      ).timeout(const Duration(seconds: 2));

      expect(await _updateDirectory(temp).list().toList(), isEmpty);
    });
  });

  group('AppReleaseChecker.downloadAndInstall', () {
    test('hands the verified APK to the installer', () async {
      final release = (await checker().latest())!;
      String? installed;

      final file = await checker().downloadAndInstall(
        release,
        (apkPath) async => installed = apkPath,
      );

      expect(installed, file.path);
      expect(await File(installed!).readAsBytes(), _apkBytes);
    });

    test('never calls the installer when the digest does not match', () async {
      responses[_sumsUrl] = '${'2' * 64}  $_apkName\n';
      final release = (await checker().latest())!;
      var installs = 0;

      await expectLater(
        checker().downloadAndInstall(release, (apkPath) async => installs++),
        throwsA(isA<AppReleaseException>()),
      );
      expect(installs, 0);
    });
  });

  group('AppReleaseChecker.parseChecksum', () {
    test('finds the APK among text and binary entries', () {
      final document =
          '${'a' * 64}  first.apk\n'
          '${'B' * 64}  $_apkName\n'
          '${'c' * 64} *last.apk\n';

      expect(AppReleaseChecker.parseChecksum(document, _apkName), 'b' * 64);
    });

    test('returns null for no match or a truncated digest', () {
      expect(AppReleaseChecker.parseChecksum('', _apkName), isNull);
      expect(
        AppReleaseChecker.parseChecksum('${'a' * 63}  $_apkName\n', _apkName),
        isNull,
      );
    });
  });
}
