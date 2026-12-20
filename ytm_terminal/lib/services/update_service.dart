import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// Metadata describing the latest GitHub release and whether an update is available.
class UpdateInfo {
  final bool hasUpdate;
  final String latestVersion;
  final String? downloadUrl;
  final String releaseNotes;
  final String? assetName;
  final int? fileSizeBytes;
  final String? expectedSha256;

  const UpdateInfo({
    required this.hasUpdate,
    required this.latestVersion,
    this.downloadUrl,
    this.releaseNotes = '',
    this.assetName,
    this.fileSizeBytes,
    this.expectedSha256,
  });

  /// Convenience alias for [assetName].
  String? get apkName => assetName;
}

class _DigestSink implements Sink<Digest> {
  Digest? value;

  @override
  void add(Digest data) {
    value = data;
  }

  @override
  void close() {}
}

/// Checks GitHub Releases for newer APKs, verifies download integrity, and
/// triggers Android in-app installation.
class UpdateService {
  static const String appVersion = '1.3.1';
  static const MethodChannel _channel = MethodChannel('com.ytmterminal/updater');
  static const int _maxRedirects = 5;

  final Uri Function(String repo)? _releaseApiUriBuilder;
  final Future<Directory> Function()? _tempDirProvider;
  final Future<String> Function()? _abiProvider;
  final Future<void> Function(String filePath)? _apkInstaller;

  const UpdateService({
    Uri Function(String repo)? releaseApiUriBuilder,
    Future<Directory> Function()? tempDirProvider,
    Future<String> Function()? abiProvider,
    Future<void> Function(String filePath)? apkInstaller,
  }) : _releaseApiUriBuilder = releaseApiUriBuilder,
       _tempDirProvider = tempDirProvider,
       _abiProvider = abiProvider,
       _apkInstaller = apkInstaller;

  /// Returns the device's primary Android ABI (e.g. `arm64-v8a`, `armeabi-v7a`,
  /// `x86_64`), falling back safely to `arm64-v8a` on non-Android platforms or
  /// if the native channel is unavailable.
  Future<String> getDeviceAbi() async {
    if (_abiProvider != null) {
      final provided = (await _abiProvider()).trim();
      return provided.isEmpty ? 'arm64-v8a' : provided;
    }
    if (!Platform.isAndroid) {
      return 'arm64-v8a';
    }
    try {
      final abi = await _channel.invokeMethod<String>('getPrimaryAbi');
      final cleaned = (abi ?? '').trim();
      return cleaned.isEmpty ? 'arm64-v8a' : cleaned;
    } on MissingPluginException {
      return 'arm64-v8a';
    } on PlatformException {
      return 'arm64-v8a';
    } catch (_) {
      return 'arm64-v8a';
    }
  }

  /// Fetches the latest release from
  /// `https://api.github.com/repos/<githubRepo>/releases/latest`, selects the
  /// best APK for [preferredAbi] (or the current device ABI), and compares its
  /// semver `tag_name` against [appVersion].
  Future<UpdateInfo> checkLatestRelease(
    String githubRepo, {
    String? preferredAbi,
  }) async {
    final repo = githubRepo.trim().replaceAll(RegExp(r'^/+|/+$'), '');
    final segments = repo.split('/');
    if (segments.length != 2 ||
        segments[0].isEmpty ||
        segments[1].isEmpty) {
      throw ArgumentError.value(
        githubRepo,
        'githubRepo',
        'Expected "<owner>/<repo>" format.',
      );
    }

    final targetAbi =
        (preferredAbi != null && preferredAbi.trim().isNotEmpty)
            ? preferredAbi.trim()
            : await getDeviceAbi();

    final uri =
        _releaseApiUriBuilder?.call(repo) ??
        Uri.parse('https://api.github.com/repos/$repo/releases/latest');

    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 12);
    try {
      final request = await client.getUrl(uri);
      request.headers.set(
        HttpHeaders.acceptHeader,
        'application/vnd.github+json',
      );
      request.headers.set(HttpHeaders.userAgentHeader, 'ytm-terminal-updater');

      final response = await request.close();
      final body = await response.transform(utf8.decoder).join();
      if (response.statusCode != HttpStatus.ok) {
        throw HttpException(
          'GitHub API returned HTTP ${response.statusCode}',
          uri: uri,
        );
      }

      final data = jsonDecode(body) as Map<String, dynamic>;
      final rawTag = (data['tag_name'] as String? ?? '').trim();
      final latestVersion = _stripTagPrefix(rawTag);
      final releaseNotes = (data['body'] as String? ?? '').trim();
      final assets = (data['assets'] as List<dynamic>? ?? const [])
          .whereType<Map<String, dynamic>>()
          .toList();

      final selectedAsset = selectBestApkAsset(
        assets,
        preferredAbi: targetAbi,
      );
      final downloadUrl = selectedAsset?['browser_download_url'] as String?;
      final assetName = selectedAsset?['name'] as String?;
      final fileSizeBytes = (selectedAsset?['size'] as num?)?.toInt();

      String? expectedSha256 = extractSha256FromDigest(
        selectedAsset?['digest'] as String?,
      );
      if (expectedSha256 == null && assetName != null) {
        expectedSha256 = await _fetchCompanionSha256(
          client,
          assets,
          assetName,
        );
      }

      final hasUpdate =
          latestVersion.isNotEmpty && isNewerVersion(latestVersion, appVersion);

      return UpdateInfo(
        hasUpdate: hasUpdate,
        latestVersion: latestVersion.isEmpty ? appVersion : latestVersion,
        downloadUrl: downloadUrl,
        releaseNotes: releaseNotes,
        assetName: assetName,
        fileSizeBytes: fileSizeBytes,
        expectedSha256: expectedSha256,
      );
    } finally {
      client.close(force: true);
    }
  }

  /// Quietly checks for a newer release without ever throwing network or parse
  /// errors. Returns `null` when [githubRepo] is empty or the check fails.
  Future<UpdateInfo?> checkSilently(
    String githubRepo, {
    String? preferredAbi,
  }) async {
    if (githubRepo.trim().isEmpty) return null;
    try {
      return await checkLatestRelease(
        githubRepo,
        preferredAbi: preferredAbi,
      ).timeout(const Duration(seconds: 8));
    } catch (_) {
      return null;
    }
  }

  /// Downloads an APK from [url] into a temporary file, reporting progress in
  /// `[0.0, 1.0]`, verifying APK/ZIP (`PK`) magic bytes and optional
  /// [expectedSha256], and returning the local file path.
  Future<String> downloadApk(
    String url, {
    void Function(double progress)? onProgress,
    String? expectedSha256,
    String? fileName,
  }) async {
    final initialUri = validateDownloadUrl(url);
    final normalizedExpected =
        (expectedSha256 != null && expectedSha256.trim().isNotEmpty)
            ? _normalizeExpectedSha256(expectedSha256)
            : null;

    final client = HttpClient()
      ..autoUncompress = false
      ..connectionTimeout = const Duration(seconds: 15);
    File? downloadedFile;
    try {
      final response = await _getWithValidatedRedirects(client, initialUri);
      if (response.statusCode != HttpStatus.ok) {
        throw HttpException(
          'APK download failed with HTTP ${response.statusCode}',
          uri: initialUri,
        );
      }

      final tempDir = _tempDirProvider != null
          ? await _tempDirProvider()
          : await getTemporaryDirectory();
      final safeName = _sanitizeFileName(fileName ?? 'ytm_terminal_update.apk');
      final filePath = p.join(tempDir.path, safeName);
      downloadedFile = File(filePath);
      final sink = downloadedFile.openWrite();

      final digestSink = _DigestSink();
      final hashInput = sha256.startChunkedConversion(digestSink);
      final headerBytes = <int>[];
      final totalBytes = response.contentLength;
      var receivedBytes = 0;

      try {
        await for (final chunk in response) {
          if (chunk.isEmpty) continue;
          sink.add(chunk);
          hashInput.add(chunk);
          if (headerBytes.length < 2) {
            final need = 2 - headerBytes.length;
            headerBytes.addAll(chunk.take(need));
          }
          receivedBytes += chunk.length;
          if (totalBytes > 0) {
            onProgress?.call((receivedBytes / totalBytes).clamp(0.0, 1.0));
          } else {
            onProgress?.call(0.0);
          }
        }
        await sink.flush();
      } finally {
        await sink.close();
        hashInput.close();
      }

      if (receivedBytes < 4 ||
          headerBytes.length < 2 ||
          headerBytes[0] != 0x50 ||
          headerBytes[1] != 0x4B) {
        await _deleteQuietly(downloadedFile);
        throw StateError(
          'Downloaded file is not a valid APK (missing ZIP/PK magic bytes).',
        );
      }

      final actualSha256 = digestSink.value?.toString().toLowerCase() ?? '';
      if (normalizedExpected != null && actualSha256 != normalizedExpected) {
        await _deleteQuietly(downloadedFile);
        throw StateError(
          'APK SHA-256 verification failed: expected $normalizedExpected, '
          'got $actualSha256.',
        );
      }

      onProgress?.call(1.0);
      return filePath;
    } catch (_) {
      if (downloadedFile != null) {
        await _deleteQuietly(downloadedFile);
      }
      rethrow;
    } finally {
      client.close(force: true);
    }
  }

  /// Downloads an APK directly from an HTTPS or local LAN HTTP URL, verifying
  /// APK header magic bytes and optional [expectedSha256].
  Future<String> downloadFromDirectUrl(
    String apkUrl, {
    void Function(double progress)? onProgress,
    String? expectedSha256,
  }) {
    validateDownloadUrl(apkUrl);
    return downloadApk(
      apkUrl,
      onProgress: onProgress,
      expectedSha256: expectedSha256,
    );
  }

  /// Triggers the native Android installer for an already-downloaded APK file.
  Future<void> installApk(String filePath) async {
    final file = File(filePath);
    if (!await file.exists()) {
      throw StateError('APK file does not exist: $filePath');
    }
    final bytes = await file.openRead(0, 2).expand((c) => c).toList();
    if (bytes.length < 2 || bytes[0] != 0x50 || bytes[1] != 0x4B) {
      throw StateError('File is not a valid APK (missing ZIP/PK magic bytes).');
    }

    if (_apkInstaller != null) {
      await _apkInstaller(filePath);
      return;
    }
    await _channel.invokeMethod('installApk', {'path': filePath});
  }

  /// Backwards-compatible helper that downloads the APK from [url], reports
  /// progress in `[0.0, 1.0]`, verifies integrity, and invokes the Android
  /// installer.
  Future<void> downloadAndInstallApk(
    String url,
    void Function(double progress) onProgress, {
    String? expectedSha256,
  }) async {
    final filePath = await downloadApk(
      url,
      onProgress: onProgress,
      expectedSha256: expectedSha256,
    );
    await installApk(filePath);
  }

  /// Validates that [rawUrl] uses `https://`, or `http://` restricted strictly
  /// to local LAN / loopback hosts (`192.168.*`, `10.*`, `172.16-31.*`,
  /// `127.0.0.1`, `localhost`, `::1`).
  static Uri validateDownloadUrl(String rawUrl) {
    final trimmed = rawUrl.trim();
    final uri = Uri.tryParse(trimmed);
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
      throw ArgumentError.value(
        rawUrl,
        'apkUrl',
        'Invalid download URL. Expected an HTTPS or local LAN HTTP URL.',
      );
    }

    final scheme = uri.scheme.toLowerCase();
    if (scheme == 'https') {
      return uri;
    }
    if (scheme == 'http') {
      if (isLocalLanHost(uri.host)) {
        return uri;
      }
      throw ArgumentError.value(
        rawUrl,
        'apkUrl',
        'Plain HTTP downloads are rejected for public internet hosts. '
            'Use HTTPS or a local LAN address (192.168.x.x, 10.x.x.x, '
            '172.16-31.x.x, 127.0.0.1).',
      );
    }
    throw ArgumentError.value(
      rawUrl,
      'apkUrl',
      'Unsupported URL scheme "$scheme". Only HTTPS and local LAN HTTP are allowed.',
    );
  }

  /// Returns `true` if [rawUrl] satisfies [validateDownloadUrl].
  static bool isAllowedDownloadUrl(String rawUrl) {
    try {
      validateDownloadUrl(rawUrl);
      return true;
    } on ArgumentError {
      return false;
    }
  }

  /// Returns `true` if [host] is a loopback or RFC1918 private LAN address.
  static bool isLocalLanHost(String host) {
    var clean = host.trim().toLowerCase();
    if (clean.startsWith('[') && clean.endsWith(']')) {
      clean = clean.substring(1, clean.length - 1);
    }
    if (clean == 'localhost' || clean == '::1') {
      return true;
    }

    final addr = InternetAddress.tryParse(clean);
    if (addr == null) return false;

    if (addr.type == InternetAddressType.IPv4) {
      final b = addr.rawAddress;
      if (b.length != 4) return false;
      // 127.0.0.1 loopback
      if (b[0] == 127 && b[1] == 0 && b[2] == 0 && b[3] == 1) return true;
      // 10.0.0.0/8
      if (b[0] == 10) return true;
      // 192.168.0.0/16
      if (b[0] == 192 && b[1] == 168) return true;
      // 172.16.0.0/12 (172.16.0.0 - 172.31.255.255)
      if (b[0] == 172 && b[1] >= 16 && b[1] <= 31) return true;
      return false;
    }

    if (addr.type == InternetAddressType.IPv6) {
      return addr.isLoopback;
    }

    return false;
  }

  /// Compares two SemVer version strings, supporting optional leading `v`/`V`,
  /// pre-release tags (e.g. `1.2.0-rc.1 < 1.2.0`), and ignoring `+build`
  /// metadata. Returns `< 0` if `a < b`, `0` if equal, `> 0` if `a > b`.
  static int compareVersions(String a, String b) {
    final parsedA = _parseVersion(a);
    final parsedB = _parseVersion(b);

    final maxLen = parsedA.core.length > parsedB.core.length
        ? parsedA.core.length
        : parsedB.core.length;

    for (var i = 0; i < maxLen; i++) {
      final va = i < parsedA.core.length ? parsedA.core[i] : 0;
      final vb = i < parsedB.core.length ? parsedB.core[i] : 0;
      if (va != vb) return va.compareTo(vb);
    }

    final preA = parsedA.preRelease;
    final preB = parsedB.preRelease;
    if (preA.isEmpty && preB.isEmpty) return 0;
    // Per SemVer 2.0.0: a normal release has higher precedence than a pre-release.
    if (preA.isEmpty) return 1;
    if (preB.isEmpty) return -1;

    final preLen = preA.length < preB.length ? preA.length : preB.length;
    for (var i = 0; i < preLen; i++) {
      final idA = preA[i];
      final idB = preB[i];
      if (idA == idB) continue;

      final numA = int.tryParse(idA);
      final numB = int.tryParse(idB);
      if (numA != null && numB != null) {
        return numA.compareTo(numB);
      }
      if (numA != null) return -1; // Numeric identifiers have lower precedence.
      if (numB != null) return 1;
      return idA.compareTo(idB);
    }
    return preA.length.compareTo(preB.length);
  }

  /// Returns `true` if [latest] is strictly newer than [current].
  static bool isNewerVersion(String latest, String current) {
    return compareVersions(latest, current) > 0;
  }

  /// Selects the best matching APK asset from GitHub release [assets] for
  /// [preferredAbi], falling back to `arm64-v8a`, then universal / generic APK,
  /// then any available `.apk`.
  static Map<String, dynamic>? selectBestApkAsset(
    List<Map<String, dynamic>> assets, {
    String? preferredAbi,
  }) {
    final apkAssets = assets.where((asset) {
      final name = (asset['name'] as String? ?? '').toLowerCase();
      final url = asset['browser_download_url'] as String? ?? '';
      return name.endsWith('.apk') && url.isNotEmpty;
    }).toList();

    if (apkAssets.isEmpty) return null;

    final preferred = (preferredAbi ?? '').trim().toLowerCase();

    int priorityFor(String name) {
      final lower = name.toLowerCase();
      if (preferred.isNotEmpty && _matchesAbi(lower, preferred)) {
        return 0;
      }
      if (_matchesAbi(lower, 'arm64-v8a')) {
        return 1;
      }
      if (lower.contains('universal')) {
        return 2;
      }
      if (lower == 'app-release.apk' ||
          lower == 'release.apk' ||
          (!_containsAnyAbiTag(lower))) {
        return 3;
      }
      return 4;
    }

    apkAssets.sort((a, b) {
      final pa = priorityFor(a['name'] as String? ?? '');
      final pb = priorityFor(b['name'] as String? ?? '');
      return pa.compareTo(pb);
    });

    return apkAssets.first;
  }

  /// Extracts a normalized 64-char hex SHA-256 hash from a GitHub Release asset
  /// `digest` field (e.g. `"sha256:abcdef..."`).
  static String? extractSha256FromDigest(String? digest) {
    if (digest == null) return null;
    var cleaned = digest.trim().toLowerCase();
    if (cleaned.startsWith('sha256:')) {
      cleaned = cleaned.substring('sha256:'.length).trim();
    }
    return RegExp(r'^[0-9a-f]{64}$').hasMatch(cleaned) ? cleaned : null;
  }

  /// Parses a SHA-256 hex string from a `.sha256` / `sha256sum` text file.
  static String? extractSha256FromText(String text, {String? assetName}) {
    final lines = const LineSplitter().convert(text);
    final hexPattern = RegExp(r'\b([0-9a-fA-F]{64})\b');
    final target = assetName?.toLowerCase();

    if (target != null && target.isNotEmpty) {
      for (final line in lines) {
        if (line.toLowerCase().contains(target)) {
          final match = hexPattern.firstMatch(line);
          if (match != null) return match.group(1)!.toLowerCase();
        }
      }
    }

    for (final line in lines) {
      final match = hexPattern.firstMatch(line.trim());
      if (match != null) return match.group(1)!.toLowerCase();
    }
    return null;
  }

  Future<HttpClientResponse> _getWithValidatedRedirects(
    HttpClient client,
    Uri initialUri,
  ) async {
    var currentUri = initialUri;
    for (var redirects = 0; redirects <= _maxRedirects; redirects++) {
      final request = await client.getUrl(currentUri);
      request.followRedirects = false;
      request.headers.set(HttpHeaders.userAgentHeader, 'ytm-terminal-updater');

      final response = await request.close();
      final status = response.statusCode;
      if (status == HttpStatus.movedPermanently ||
          status == HttpStatus.found ||
          status == HttpStatus.seeOther ||
          status == HttpStatus.temporaryRedirect ||
          status == HttpStatus.permanentRedirect) {
        final location = response.headers.value(HttpHeaders.locationHeader);
        await response.drain<void>();
        if (location == null || location.isEmpty) {
          throw HttpException(
            'Redirect response missing Location header (HTTP $status)',
            uri: currentUri,
          );
        }
        final nextUri = currentUri.resolve(location);
        currentUri = validateDownloadUrl(nextUri.toString());
        continue;
      }
      return response;
    }
    throw HttpException(
      'Too many redirects while downloading APK',
      uri: initialUri,
    );
  }

  Future<String?> _fetchCompanionSha256(
    HttpClient client,
    List<Map<String, dynamic>> assets,
    String apkName,
  ) async {
    final lowerApk = apkName.toLowerCase();
    final candidates = <String>{
      '$lowerApk.sha256',
      '$lowerApk.sha256sum',
      'sha256sums.txt',
      'checksums.txt',
    };

    Map<String, dynamic>? checksumAsset;
    for (final asset in assets) {
      final name = (asset['name'] as String? ?? '').toLowerCase();
      if (name == '$lowerApk.sha256' || name == '$lowerApk.sha256sum') {
        checksumAsset = asset;
        break;
      }
    }
    checksumAsset ??= assets.cast<Map<String, dynamic>?>().firstWhere(
      (asset) =>
          candidates.contains((asset?['name'] as String? ?? '').toLowerCase()),
      orElse: () => null,
    );

    final url = checksumAsset?['browser_download_url'] as String?;
    if (url == null || url.isEmpty) return null;

    try {
      final uri = validateDownloadUrl(url);
      final response = await _getWithValidatedRedirects(
        client,
        uri,
      ).timeout(const Duration(seconds: 5));
      if (response.statusCode != HttpStatus.ok) {
        await response.drain<void>();
        return null;
      }
      final body = await response
          .transform(utf8.decoder)
          .join()
          .timeout(const Duration(seconds: 5));
      return extractSha256FromText(body, assetName: apkName);
    } catch (_) {
      return null;
    }
  }

  static String _normalizeExpectedSha256(String raw) {
    final parsed = extractSha256FromDigest(raw);
    if (parsed == null) {
      throw StateError(
        'Invalid expected SHA-256 format (expected 64 hex characters).',
      );
    }
    return parsed;
  }

  static String _stripTagPrefix(String raw) {
    var cleaned = raw.trim();
    if (cleaned.startsWith('v') || cleaned.startsWith('V')) {
      cleaned = cleaned.substring(1);
    }
    final plusIndex = cleaned.indexOf('+');
    if (plusIndex != -1) {
      cleaned = cleaned.substring(0, plusIndex);
    }
    return cleaned.trim();
  }

  static ({List<int> core, List<String> preRelease}) _parseVersion(String raw) {
    final stripped = _stripTagPrefix(raw);
    final dashIndex = stripped.indexOf('-');
    final coreStr = dashIndex == -1 ? stripped : stripped.substring(0, dashIndex);
    final preStr = dashIndex == -1 ? '' : stripped.substring(dashIndex + 1);

    final core = coreStr
        .split('.')
        .map((part) => int.tryParse(part.trim()) ?? 0)
        .toList();
    final preRelease = preStr.isEmpty
        ? const <String>[]
        : preStr
              .split('.')
              .map((part) => part.trim())
              .where((part) => part.isNotEmpty)
              .toList();

    return (core: core, preRelease: preRelease);
  }

  static bool _matchesAbi(String fileNameLower, String abiLower) {
    switch (abiLower) {
      case 'arm64-v8a':
      case 'arm64':
        return fileNameLower.contains('arm64-v8a') ||
            fileNameLower.contains('arm64');
      case 'armeabi-v7a':
      case 'armeabi':
      case 'armv7':
        return fileNameLower.contains('armeabi-v7a') ||
            fileNameLower.contains('armeabi') ||
            fileNameLower.contains('armv7');
      case 'x86_64':
      case 'x64':
        return fileNameLower.contains('x86_64') ||
            fileNameLower.contains('x64');
      case 'x86':
        return fileNameLower.contains('x86') &&
            !fileNameLower.contains('x86_64');
      default:
        return fileNameLower.contains(abiLower);
    }
  }

  static bool _containsAnyAbiTag(String fileNameLower) {
    return fileNameLower.contains('arm64') ||
        fileNameLower.contains('armeabi') ||
        fileNameLower.contains('armv7') ||
        fileNameLower.contains('x86_64') ||
        fileNameLower.contains('x86');
  }

  static String _sanitizeFileName(String name) {
    final base = p.basename(name).replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');
    if (base.isEmpty || !base.toLowerCase().endsWith('.apk')) {
      return 'ytm_terminal_update.apk';
    }
    return base;
  }

  static Future<void> _deleteQuietly(File file) async {
    try {
      if (await file.exists()) {
        await file.delete();
      }
    } catch (_) {}
  }
}
