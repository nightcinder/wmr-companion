import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path_provider/path_provider.dart';
import 'package:wmr_core/protocol/firmware_version.dart';

/// The GitHub Releases endpoint for the latest wmr-companion release.
const String appLatestReleaseUrl =
    'https://api.github.com/repos/nightcinder/wmr-companion/releases/latest';

/// Matches the unified tester APK, for example
/// `wmr-companion-0.3.25-unified-arm64-v8a.apk`.
final RegExp unifiedApkPattern = RegExp(
  r'^wmr-companion-.+-unified-arm64-v8a\.apk$',
);

/// One published wmr-companion release with the assets the in-app updater
/// needs: the unified arm64-v8a APK and the `SHA256SUMS` file covering it.
class AppRelease {
  const AppRelease({
    required this.version,
    required this.tagName,
    required this.apkName,
    required this.apkUrl,
    required this.checksumUrl,
  });

  /// The release version, parsed from `tag_name`.
  final WmrSemanticVersion version;

  /// The raw release tag, for example `v0.3.25`.
  final String tagName;

  /// The APK asset's file name, as listed in `SHA256SUMS`.
  final String apkName;

  final Uri apkUrl;
  final Uri checksumUrl;

  /// Parses a GitHub `releases/latest` response.
  ///
  /// Returns null unless the document names a version tag, exactly one
  /// unified-arm64-v8a APK, and `SHA256SUMS`, each with an `https` download
  /// URL. Installs are fail-closed: a release missing any of those cannot be
  /// verified and is treated as "no update".
  static AppRelease? parse(String body) {
    final Object? decoded;
    try {
      decoded = jsonDecode(body);
    } on FormatException {
      return null;
    }
    if (decoded is! Map) return null;

    final tag = decoded['tag_name'];
    if (tag is! String) return null;
    final version = WmrSemanticVersion.tryParse(tag);
    if (version == null) return null;

    final assets = decoded['assets'];
    if (assets is! List) return null;

    String? apkName;
    Uri? apkUrl;
    Uri? checksumUrl;
    var apkCount = 0;
    for (final asset in assets) {
      if (asset is! Map) continue;
      final name = asset['name'];
      final url = asset['browser_download_url'];
      if (name is! String || url is! String) continue;
      final uri = _httpsUri(url);
      if (uri == null) continue;
      if (name == 'SHA256SUMS') {
        checksumUrl = uri;
      } else if (unifiedApkPattern.hasMatch(name)) {
        apkCount++;
        apkName = name;
        apkUrl = uri;
      }
    }
    if (apkCount != 1 || apkName == null || apkUrl == null) return null;
    if (checksumUrl == null) return null;

    return AppRelease(
      version: version,
      tagName: tag,
      apkName: apkName,
      apkUrl: apkUrl,
      checksumUrl: checksumUrl,
    );
  }

  static Uri? _httpsUri(String value) {
    final uri = Uri.tryParse(value);
    if (uri == null || uri.scheme != 'https' || uri.host.isEmpty) return null;
    return uri;
  }
}

/// Fetches a document, or null when the request failed or was not a 200.
typedef AppReleaseFetcher = Future<String?> Function(Uri uri);

/// Streams [uri] into [destination].
typedef AppFileDownloader = Future<void> Function(Uri uri, File destination);

/// Installs an APK file whose SHA-256 digest has been verified.
///
/// Production wiring passes the platform installer's `installApk` method;
/// keeping it a function lets the checker be unit tested without the Android
/// channel.
typedef AppApkInstaller = Future<void> Function(String apkPath);

/// A download or verification failure. The APK is never handed to the
/// installer when one of these escapes.
class AppReleaseException implements Exception {
  const AppReleaseException(this.message);

  final String message;

  @override
  String toString() => 'AppReleaseException: $message';
}

/// Reads the latest wmr-companion release and downloads its APK with a
/// verified SHA-256 digest.
///
/// [fetch] and [download] are injectable for tests; [cacheFor] keeps repeat
/// screen builds from re-querying GitHub. Network and parse failures degrade
/// to null from [latest], matching the bridge release checker's "no banner
/// rather than an error" behaviour.
///
/// The built-in HTTP fetcher bounds release document and `SHA256SUMS`
/// requests with [fetchTimeout]. The APK downloader bounds response headers
/// with [downloadHeaderTimeout], body inactivity with [downloadStallTimeout],
/// and the whole transfer with [downloadTimeout], so a slow but progressing
/// download can finish while a stalled header or body is aborted. On expiry
/// the client is aborted and [AppReleaseException] is raised (and, for a
/// download, the partial file is deleted by [downloadVerified]); [latest]
/// turns that into a null result.
class AppReleaseChecker {
  /// Overall deadline for the release document and `SHA256SUMS` requests.
  static const Duration defaultFetchTimeout = Duration(seconds: 8);

  /// Deadline for the APK download to connect and return response headers.
  static const Duration defaultDownloadHeaderTimeout = Duration(seconds: 30);

  /// Longest silence allowed between APK body chunks before aborting.
  static const Duration defaultDownloadStallTimeout = Duration(seconds: 30);

  /// Generous overall cap on the APK download, including headers and body.
  ///
  /// The published unified APK is about 430 MB, so slow links still need
  /// several minutes to finish a legitimate download.
  static const Duration defaultDownloadTimeout = Duration(minutes: 15);

  AppReleaseChecker({
    AppReleaseFetcher? fetch,
    AppFileDownloader? download,
    Future<Directory> Function()? tempDirectory,
    DateTime Function()? clock,
    Uri? latestReleaseUri,
    Duration fetchTimeout = defaultFetchTimeout,
    Duration downloadHeaderTimeout = defaultDownloadHeaderTimeout,
    Duration downloadStallTimeout = defaultDownloadStallTimeout,
    Duration downloadTimeout = defaultDownloadTimeout,
    this.cacheFor = const Duration(hours: 1),
  }) : _fetch = fetch ?? ((uri) => _fetchDocument(uri, timeout: fetchTimeout)),
       _download =
           download ??
           ((uri, destination) => _downloadToFile(
             uri,
             destination,
             headerTimeout: downloadHeaderTimeout,
             stallTimeout: downloadStallTimeout,
             overallTimeout: downloadTimeout,
           )),
       _tempDirectory = tempDirectory ?? getTemporaryDirectory,
       _clock = clock ?? DateTime.now,
       _latestReleaseUri = latestReleaseUri ?? Uri.parse(appLatestReleaseUrl);

  final AppReleaseFetcher _fetch;
  final AppFileDownloader _download;
  final Future<Directory> Function() _tempDirectory;
  final DateTime Function() _clock;
  final Uri _latestReleaseUri;
  final Duration cacheFor;

  ({DateTime at, AppRelease release})? _cached;

  /// The latest release, or null while unknown, offline or unverifiable.
  Future<AppRelease?> latest() async {
    final cached = _cached;
    if (cached != null && _clock().difference(cached.at) < cacheFor) {
      return cached.release;
    }
    try {
      final body = await _fetch(_latestReleaseUri);
      if (body == null) return null;
      final release = AppRelease.parse(body);
      if (release != null) _cached = (at: _clock(), release: release);
      return release;
    } catch (_) {
      // Offline, DNS failure or a timeout: no banner rather than an error.
      return null;
    }
  }

  /// Downloads [release]'s APK into temporary storage and verifies its
  /// SHA-256 digest against `SHA256SUMS`.
  ///
  /// Returns the verified file. Throws [AppReleaseException] when the download
  /// fails, the checksum file has no entry for the APK, or the digests differ;
  /// in every failure the partial file is deleted before the error escapes.
  Future<File> downloadVerified(AppRelease release) async {
    final root = await _tempDirectory();
    final directory = Directory(
      '${root.path}${Platform.pathSeparator}wmr-companion-update',
    );
    await directory.create(recursive: true);
    final destination = File(
      '${directory.path}${Platform.pathSeparator}${release.apkName}',
    );
    try {
      await _download(release.apkUrl, destination);
      final expected = await _expectedDigest(release);
      final actual = await _fileDigest(destination);
      if (expected != actual) {
        throw AppReleaseException(
          'SHA-256 mismatch for ${release.apkName}: '
          'expected $expected, got $actual',
        );
      }
      return destination;
    } catch (_) {
      if (await destination.exists()) await destination.delete();
      rethrow;
    }
  }

  /// Downloads and verifies [release], then passes the verified file's path to
  /// [install]. [install] is not called when verification fails.
  Future<File> downloadAndInstall(
    AppRelease release,
    AppApkInstaller install,
  ) async {
    final apk = await downloadVerified(release);
    await install(apk.path);
    return apk;
  }

  /// The digest `SHA256SUMS` lists for [release]'s APK.
  Future<String> _expectedDigest(AppRelease release) async {
    final body = await _fetch(release.checksumUrl);
    if (body == null) {
      throw const AppReleaseException('SHA256SUMS could not be downloaded');
    }
    final digest = parseChecksum(body, release.apkName);
    if (digest == null) {
      throw AppReleaseException(
        'SHA256SUMS has no entry for ${release.apkName}',
      );
    }
    return digest;
  }

  /// Finds the digest for [apkName] in a `sha256sum` document.
  ///
  /// Accepts the text and binary (`*`) markers and any run of whitespace, so
  /// both `sha256sum` output and GitHub's recomputed file parse.
  static String? parseChecksum(String document, String apkName) {
    for (final line in const LineSplitter().convert(document)) {
      final match = _checksumLine.firstMatch(line.trim());
      if (match != null && match.group(2) == apkName) {
        return match.group(1)!.toLowerCase();
      }
    }
    return null;
  }

  static final RegExp _checksumLine = RegExp(r'^([0-9a-fA-F]{64})\s+\*?(\S+)$');

  static Future<String> _fileDigest(File file) async =>
      (await sha256.bind(file.openRead()).first).toString();

  static Future<String?> _fetchDocument(
    Uri uri, {
    required Duration timeout,
  }) async {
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
      return await requestFuture.timeout(
        timeout,
        onTimeout: () {
          // Closing the client aborts a connection that has accepted but is
          // stalled before headers or partway through the body.
          client.close(force: true);
          throw const AppReleaseException(
            'Timed out downloading the release document.',
          );
        },
      );
    } finally {
      client.close(force: true);
    }
  }

  static Future<void> _downloadToFile(
    Uri uri,
    File destination, {
    required Duration headerTimeout,
    required Duration stallTimeout,
    required Duration overallTimeout,
  }) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 10);
    final overallClock = Stopwatch()..start();
    IOSink? sink;
    StreamSubscription<List<int>>? subscription;
    var aborted = false;
    var clientClosed = false;
    void closeClient() {
      if (clientClosed) return;
      clientClosed = true;
      client.close(force: true);
    }

    try {
      final headerFuture = () async {
        final request = await client.getUrl(uri);
        request.headers.set(HttpHeaders.userAgentHeader, 'wmr-companion');
        return request.close();
      }();
      final HttpClientResponse response;
      final headerDeadline = headerTimeout <= overallTimeout
          ? headerTimeout
          : overallTimeout;
      try {
        response = await headerFuture.timeout(
          headerDeadline,
          onTimeout: () {
            closeClient();
            throw const AppReleaseException(
              'Timed out waiting for the update download to start.',
            );
          },
        );
      } on TimeoutException {
        closeClient();
        throw const AppReleaseException(
          'Timed out waiting for the update download to start.',
        );
      }
      if (response.statusCode != HttpStatus.ok) {
        throw AppReleaseException(
          'APK download failed with HTTP ${response.statusCode}',
        );
      }
      sink = destination.openWrite();
      final body = Completer<void>();
      subscription = response
          .timeout(stallTimeout)
          .listen(
            (chunk) {
              if (!aborted) sink?.add(chunk);
            },
            onError: (Object error, StackTrace stackTrace) {
              if (aborted || body.isCompleted) return;
              aborted = true;
              if (error is TimeoutException) closeClient();
              body.completeError(
                error is TimeoutException
                    ? const AppReleaseException(
                        'Timed out receiving the update download.',
                      )
                    : error,
                stackTrace,
              );
            },
            onDone: () {
              if (!aborted && !body.isCompleted) body.complete();
            },
            cancelOnError: true,
          );
      final remaining = overallTimeout - overallClock.elapsed;
      if (remaining <= Duration.zero) {
        closeClient();
        throw const AppReleaseException('Timed out downloading the update.');
      }
      await body.future.timeout(
        remaining,
        onTimeout: () {
          aborted = true;
          closeClient();
          throw const AppReleaseException('Timed out downloading the update.');
        },
      );
    } finally {
      // Stop any late chunks before [downloadVerified] deletes the partial
      // file, and always release the connection.
      aborted = true;
      await subscription?.cancel();
      subscription = null;
      await sink?.close();
      sink = null;
      closeClient();
    }
  }
}
