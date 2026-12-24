import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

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

/// Result of comparing a downloaded APK's signing certificate against the
/// currently installed app signature.
class ApkSignatureCheck {
  final bool? matches;
  final bool? packageMatches;
  final String? installedCert;
  final String? apkCert;
  final String? error;

  const ApkSignatureCheck({
    this.matches,
    this.packageMatches,
    this.installedCert,
    this.apkCert,
    this.error,
  });

  bool get isMismatch => matches == false;
  bool get isKnown => matches != null;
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
  static const String appVersion = '1.5.0';
  static const int appBuildNumber = 12;
  static const String appVersionFull = '$appVersion+$appBuildNumber';
  static const String defaultGithubRepo =
      'CagatayKoroglu/Amoled-Player-yt-dlp';
  static const String prefGithubRepo = 'github_update_repo';
  static const String prefAutoUpdateCheck = 'auto_update_check';
  static const String prefAutoUpdateDownload = 'auto_update_download';
  static const String prefLastUpdateCheckMs = 'last_update_check_ms';
  static const String prefDownloadedApkPath = 'downloaded_update_apk_path';
  static const String prefDownloadedApkVersion =
      'downloaded_update_apk_version';
  static const String prefDownloadedApkSha256 = 'downloaded_update_apk_sha256';
  static const Duration autoCheckInterval = Duration(hours: 6);
  static const MethodChannel _channel = MethodChannel('com.ytmterminal/updater');
  static const int _maxRedirects = 5;
  static const int maxApkBytes = 250 * 1024 * 1024; // 250 MB
  static const int maxChecksumBytes = 64 * 1024; // 64 KB
  static const int _maxReleaseJsonBytes = 2 * 1024 * 1024; // 2 MB
  static final RegExp _githubRepoPattern = RegExp(
    r'^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$',
  );
  static final RegExp _numericSegmentPattern = RegExp(r'^\d+$');
  static final RegExp _manifestLinePattern = RegExp(
    r'^([0-9a-fA-F]{64})[ \t]+\*?(.+)$',
  );
  static final RegExp _bareHashPattern = RegExp(r'^[0-9a-fA-F]{64}$');
  static final RegExp _lowerSha256Pattern = RegExp(r'^[a-f0-9]{64}$');
  static final RegExp _controlCharsPattern = RegExp(r'[\x00-\x1f\x7f]');

  final Uri Function(String repo)? _releaseApiUriBuilder;
  final Future<Directory> Function()? _tempDirProvider;
  final Future<String> Function()? _abiProvider;
  final Future<void> Function(String filePath)? _apkInstaller;
  final Future<ApkSignatureCheck> Function(String filePath)? _signatureChecker;

  const UpdateService({
    Uri Function(String repo)? releaseApiUriBuilder,
    Future<Directory> Function()? tempDirProvider,
    Future<String> Function()? abiProvider,
    Future<void> Function(String filePath)? apkInstaller,
    Future<ApkSignatureCheck> Function(String filePath)? signatureChecker,
  }) : _releaseApiUriBuilder = releaseApiUriBuilder,
       _tempDirProvider = tempDirProvider,
       _abiProvider = abiProvider,
       _apkInstaller = apkInstaller,
       _signatureChecker = signatureChecker;

  /// Returns [savedRepo] trimmed when non-empty, otherwise [defaultGithubRepo].
  static String resolveGithubRepo(String? savedRepo) {
    final trimmed = (savedRepo ?? '').trim();
    return trimmed.isEmpty ? defaultGithubRepo : trimmed;
  }

  /// Parses a string-stored boolean preference with a safe [defaultValue].
  static bool parseBoolPref(String? raw, {bool defaultValue = true}) {
    final cleaned = (raw ?? '').trim().toLowerCase();
    if (cleaned.isEmpty) return defaultValue;
    switch (cleaned) {
      case 'true':
      case '1':
      case 'yes':
      case 'on':
        return true;
      case 'false':
      case '0':
      case 'no':
      case 'off':
        return false;
      default:
        return defaultValue;
    }
  }

  /// Returns `true` when an automatic background update check should run now.
  ///
  /// Checks are throttled to once per [interval] (default: 6 hours).
  static bool shouldAutoCheck({
    required bool enabled,
    String? lastCheckMsRaw,
    DateTime? now,
    Duration interval = autoCheckInterval,
  }) {
    if (!enabled) return false;
    final raw = (lastCheckMsRaw ?? '').trim();
    if (raw.isEmpty) return true;
    final lastMs = int.tryParse(raw);
    if (lastMs == null || lastMs <= 0) return true;
    final currentMs = (now ?? DateTime.now()).millisecondsSinceEpoch;
    if (currentMs < lastMs) return true;
    return (currentMs - lastMs) >= interval.inMilliseconds;
  }

  /// Returns `true` when [info] carries a valid 64-hex SHA-256 checksum.
  static bool hasValidSha256(UpdateInfo? info) {
    if (info == null) return false;
    return extractSha256FromDigest(info.expectedSha256) != null;
  }

  /// Downloads a SHA-256-verified release APK into `<temp/cacheDir>/updates/`
  /// and removes older staged APKs. Fails closed with [StateError] when
  /// [info] does not contain a valid SHA-256 checksum.
  Future<String> downloadVerifiedUpdate(
    UpdateInfo info, {
    void Function(double progress)? onProgress,
  }) async {
    final url = (info.downloadUrl ?? '').trim();
    if (!info.hasUpdate || url.isEmpty) {
      throw StateError('No downloadable update asset available.');
    }
    final expectedSha = extractSha256FromDigest(info.expectedSha256);
    if (expectedSha == null) {
      throw StateError(
        'SHA-256 checksum is required for automatic verified update downloads.',
      );
    }
    final filePath = await downloadApk(
      url,
      onProgress: onProgress,
      expectedSha256: expectedSha,
      fileName: info.assetName,
      allowUnverified: false,
    );
    await cleanupOldUpdates(keepFilePath: filePath);
    return filePath;
  }

  /// Validates that a previously downloaded APK in the `updates/` staging
  /// directory still exists, matches [latestInfo]'s version, has valid PK/ZIP
  /// magic bytes, and passes streaming SHA-256 verification.
  ///
  /// Returns the verified local file path, or `null` if missing/stale/invalid.
  Future<String?> getVerifiedCachedApkPath({
    required String? filePath,
    required String? cachedVersion,
    required String? cachedSha256,
    required UpdateInfo latestInfo,
  }) async {
    if (!latestInfo.hasUpdate) return null;
    final path = (filePath ?? '').trim();
    final version = (cachedVersion ?? '').trim();
    final storedSha = extractSha256FromDigest(cachedSha256);
    final expectedSha = extractSha256FromDigest(latestInfo.expectedSha256);
    if (path.isEmpty ||
        version.isEmpty ||
        storedSha == null ||
        expectedSha == null) {
      return null;
    }
    if (!_constantTimeEquals(storedSha, expectedSha)) {
      return null;
    }
    try {
      if (compareVersions(version, latestInfo.latestVersion) != 0) {
        return null;
      }
    } on FormatException {
      return null;
    }
    if (p.basename(p.dirname(path)).toLowerCase() != 'updates') {
      return null;
    }

    final file = File(path);
    try {
      if (await FileSystemEntity.type(path, followLinks: false) !=
          FileSystemEntityType.file) {
        return null;
      }
      final stat = await file.stat();
      if (stat.size < 4 || stat.size > maxApkBytes) return null;
      final header = await file.openRead(0, 2).expand((c) => c).toList();
      if (header.length < 2 || header[0] != 0x50 || header[1] != 0x4B) {
        return null;
      }
      final actualSha = await computeFileSha256(file);
      if (!_constantTimeEquals(actualSha, expectedSha)) {
        return null;
      }
      return path;
    } catch (_) {
      return null;
    }
  }

  /// Computes the lowercase hex SHA-256 digest of [file] using streaming I/O.
  static Future<String> computeFileSha256(File file) async {
    final digestSink = _DigestSink();
    final hashInput = sha256.startChunkedConversion(digestSink);
    try {
      await for (final chunk in file.openRead()) {
        if (chunk.isNotEmpty) {
          hashInput.add(chunk);
        }
      }
    } finally {
      hashInput.close();
    }
    return digestSink.value?.toString().toLowerCase() ?? '';
  }

  /// Deletes stale, corrupt, or unverified staged APKs in
  /// `<temp/cacheDir>/updates/`, preserving [keepFilePath] only when it sits
  /// directly inside `updates/` and passes basic APK magic-byte checks.
  Future<void> cleanupOldUpdates({String? keepFilePath}) async {
    try {
      final tempDir = _tempDirProvider != null
          ? await _tempDirProvider()
          : await getTemporaryDirectory();
      final updatesDir = Directory(p.join(tempDir.path, 'updates'));
      if (!await updatesDir.exists()) return;
      final updatesDirNorm = p.normalize(updatesDir.absolute.path).toLowerCase();
      String? normalizedKeep;
      if (keepFilePath != null && keepFilePath.isNotEmpty) {
        final keepAbs = p.normalize(p.absolute(keepFilePath));
        if (p.normalize(p.dirname(keepAbs)).toLowerCase() == updatesDirNorm) {
          normalizedKeep = keepAbs.toLowerCase();
        }
      }
      await for (final entity in updatesDir.list(followLinks: false)) {
        if (entity is! File) continue;
        final normalized = p.normalize(p.absolute(entity.path)).toLowerCase();
        if (normalizedKeep != null && normalized == normalizedKeep) {
          // Verify kept file is not empty or corrupt (missing PK magic bytes).
          try {
            final stat = await entity.stat();
            if (stat.size >= 4 && stat.size <= maxApkBytes) {
              final header =
                  await entity.openRead(0, 2).expand((c) => c).toList();
              if (header.length >= 2 && header[0] == 0x50 && header[1] == 0x4B) {
                continue;
              }
            }
          } catch (_) {}
        }
        await _deleteQuietly(entity);
      }
    } catch (_) {}
  }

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
    if (!_githubRepoPattern.hasMatch(repo) ||
        segments.length != 2 ||
        segments[0] == '.' ||
        segments[0] == '..' ||
        segments[1] == '.' ||
        segments[1] == '..') {
      throw ArgumentError.value(
        githubRepo,
        'githubRepo',
        'Expected "<owner>/<repo>" format with [A-Za-z0-9._-] characters only.',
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
      if (response.statusCode != HttpStatus.ok) {
        await response.drain<void>();
        throw HttpException(
          'GitHub API returned HTTP ${response.statusCode}',
          uri: uri,
        );
      }
      final bodyBytes = await _readResponseBytesWithCap(
        response,
        _maxReleaseJsonBytes,
      );
      if (bodyBytes == null) {
        throw StateError('GitHub release metadata exceeded size limit.');
      }
      final body = utf8.decode(bodyBytes);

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

      bool hasUpdate = false;
      if (latestVersion.isNotEmpty) {
        try {
          hasUpdate = isNewerVersion(latestVersion, appVersion);
        } on FormatException {
          hasUpdate = false;
        }
      }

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

  /// Downloads an APK from [url] into `<temp/cacheDir>/updates/<unique>.apk`,
  /// reporting progress in `[0.0, 1.0]`, verifying APK/ZIP (`PK`) magic bytes,
  /// enforcing a 250 MB size cap, and verifying [expectedSha256].
  ///
  /// Fails closed with a [StateError] when [expectedSha256] is omitted unless
  /// [allowUnverified] is explicitly set to `true`.
  Future<String> downloadApk(
    String url, {
    void Function(double progress)? onProgress,
    String? expectedSha256,
    String? fileName,
    bool allowUnverified = false,
  }) async {
    final initialUri = validateDownloadUrl(url);
    final normalizedExpected =
        (expectedSha256 != null && expectedSha256.trim().isNotEmpty)
            ? _normalizeExpectedSha256(expectedSha256)
            : null;
    if (normalizedExpected == null && !allowUnverified) {
      throw StateError(
        'SHA-256 checksum is required to verify this APK download. '
        'Refusing to proceed without verification unless allowUnverified is enabled.',
      );
    }

    final client = HttpClient()
      ..autoUncompress = false
      ..connectionTimeout = const Duration(seconds: 15);
    File? downloadedFile;
    try {
      final response = await _getWithValidatedRedirects(client, initialUri);
      if (response.statusCode != HttpStatus.ok) {
        await response.drain<void>();
        throw HttpException(
          'APK download failed with HTTP ${response.statusCode}',
          uri: initialUri,
        );
      }

      final totalBytes = response.contentLength;
      if (totalBytes > maxApkBytes) {
        throw StateError(
          'APK download exceeds maximum allowed size (${maxApkBytes ~/ (1024 * 1024)} MB).',
        );
      }

      final tempDir = _tempDirProvider != null
          ? await _tempDirProvider()
          : await getTemporaryDirectory();
      final updatesDir = Directory(p.join(tempDir.path, 'updates'));
      await updatesDir.create(recursive: true);
      final safeName = _sanitizeFileName(fileName ?? 'ytm_terminal_update.apk');
      final nonce = Random.secure()
          .nextInt(0x1000000)
          .toRadixString(16)
          .padLeft(6, '0');
      final uniqueName = '${DateTime.now().microsecondsSinceEpoch}_${nonce}_$safeName';
      final filePath = p.join(updatesDir.path, uniqueName);
      downloadedFile = File(filePath);
      final sink = downloadedFile.openWrite();

      final digestSink = _DigestSink();
      final hashInput = sha256.startChunkedConversion(digestSink);
      final headerBytes = <int>[];
      var receivedBytes = 0;

      try {
        await for (final chunk in response) {
          if (chunk.isEmpty) continue;
          receivedBytes += chunk.length;
          if (receivedBytes > maxApkBytes) {
            throw StateError(
              'APK download exceeded maximum allowed size (${maxApkBytes ~/ (1024 * 1024)} MB).',
            );
          }
          sink.add(chunk);
          hashInput.add(chunk);
          if (headerBytes.length < 2) {
            final need = 2 - headerBytes.length;
            headerBytes.addAll(chunk.take(need));
          }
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
      if (normalizedExpected != null &&
          !_constantTimeEquals(actualSha256, normalizedExpected)) {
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
  /// APK header magic bytes and [expectedSha256] (unless [allowUnverified] is
  /// explicitly set to `true`).
  ///
  /// Note: Android's `networkSecurityConfig` permits OS-level cleartext HTTP
  /// only for `127.0.0.1` / `localhost`. Plain HTTP to RFC1918 LAN addresses
  /// is unencrypted and should only be used on trusted networks with SHA-256
  /// verification.
  Future<String> downloadFromDirectUrl(
    String apkUrl, {
    void Function(double progress)? onProgress,
    String? expectedSha256,
    bool allowUnverified = false,
  }) {
    validateDownloadUrl(apkUrl);
    return downloadApk(
      apkUrl,
      onProgress: onProgress,
      expectedSha256: expectedSha256,
      allowUnverified: allowUnverified,
    );
  }

  /// Checks whether the signing certificate of a downloaded APK inside
  /// `cacheDir/updates/` matches the currently installed app.
  ///
  /// Returns an unknown [ApkSignatureCheck] (`matches == null`) gracefully on
  /// non-Android platforms, unit tests, or if the native channel is unavailable.
  Future<ApkSignatureCheck> checkApkSignatureMatch(String apkPath) async {
    if (_signatureChecker != null) {
      return _signatureChecker(apkPath);
    }
    if (apkPath.trim().isEmpty || _controlCharsPattern.hasMatch(apkPath)) {
      return const ApkSignatureCheck(error: 'Invalid APK file path.');
    }
    if (!Platform.isAndroid) {
      return const ApkSignatureCheck();
    }
    try {
      final raw = await _channel.invokeMethod<Map<dynamic, dynamic>>(
        'checkApkSignatureMatch',
        {'path': apkPath},
      );
      if (raw == null) {
        return const ApkSignatureCheck();
      }
      final matches = raw['matches'] is bool ? raw['matches'] as bool : null;
      final packageMatches =
          raw['packageMatches'] is bool ? raw['packageMatches'] as bool : null;
      final installedCert = raw['installedCert'] as String?;
      final apkCert = raw['apkCert'] as String?;
      return ApkSignatureCheck(
        matches: matches,
        packageMatches: packageMatches,
        installedCert: installedCert,
        apkCert: apkCert,
      );
    } on MissingPluginException {
      return const ApkSignatureCheck();
    } on PlatformException catch (e) {
      return ApkSignatureCheck(error: e.message ?? e.code);
    } catch (e) {
      return ApkSignatureCheck(error: e.toString());
    }
  }

  /// Triggers the native Android installer for an already-downloaded APK file.
  /// When [expectedSha256] is provided, it is forwarded to the native Android
  /// layer for pre-install verification.
  Future<void> installApk(String filePath, {String? expectedSha256}) async {
    if (filePath.isEmpty || _controlCharsPattern.hasMatch(filePath)) {
      throw StateError('Invalid APK file path.');
    }
    final normalizedExpected =
        (expectedSha256 != null && expectedSha256.trim().isNotEmpty)
            ? _normalizeExpectedSha256(expectedSha256)
            : null;
    if (normalizedExpected != null &&
        !_lowerSha256Pattern.hasMatch(normalizedExpected)) {
      throw StateError(
        'Invalid expected SHA-256 format (expected lowercase 64 hex characters).',
      );
    }
    final file = File(filePath);
    if (await FileSystemEntity.type(filePath, followLinks: false) !=
        FileSystemEntityType.file) {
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
    await _channel.invokeMethod('installApk', {
      'path': filePath,
      if (normalizedExpected != null) 'expectedSha256': normalizedExpected,
    });
  }

  /// Backwards-compatible helper that downloads the APK from [url], reports
  /// progress in `[0.0, 1.0]`, verifies integrity, and invokes the Android
  /// installer.
  Future<void> downloadAndInstallApk(
    String url,
    void Function(double progress) onProgress, {
    String? expectedSha256,
    bool allowUnverified = false,
  }) async {
    final filePath = await downloadApk(
      url,
      onProgress: onProgress,
      expectedSha256: expectedSha256,
      allowUnverified: allowUnverified,
    );
    await installApk(filePath, expectedSha256: expectedSha256);
  }

  /// Validates that [rawUrl] uses `https://`, or `http://` restricted strictly
  /// to local LAN / loopback hosts (`192.168.*`, `10.*`, `172.16-31.*`,
  /// `127.0.0.1`, `localhost`, `::1`).
  static Uri validateDownloadUrl(String rawUrl) {
    final trimmed = rawUrl.trim();
    if (trimmed.isEmpty ||
        trimmed.startsWith('-') ||
        _controlCharsPattern.hasMatch(trimmed)) {
      throw ArgumentError.value(
        rawUrl,
        'apkUrl',
        'Invalid download URL. Contains forbidden control characters or prefix.',
      );
    }
    final uri = Uri.tryParse(trimmed);
    if (uri == null ||
        !uri.hasScheme ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty) {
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
  ///
  /// When [assetName] is provided, only lines matching `<64-hex> [* ]<basename>`
  /// (exact basename match) are accepted — there is no fallback to arbitrary
  /// 64-hex tokens elsewhere in the manifest.
  /// When [assetName] is omitted, only a single bare 64-hex line is accepted.
  static String? extractSha256FromText(String text, {String? assetName}) {
    final lines = const LineSplitter().convert(text);
    final targetBase = assetName?.trim().isNotEmpty == true
        ? assetName!.trim().split(RegExp(r'[\\/]')).last.toLowerCase()
        : null;

    if (targetBase != null && targetBase.isNotEmpty) {
      for (final rawLine in lines) {
        final line = rawLine.trim();
        if (line.isEmpty || line.startsWith('#')) continue;
        final match = _manifestLinePattern.firstMatch(line);
        if (match == null) continue;
        final hash = match.group(1)!.toLowerCase();
        final entryPath = match.group(2)!.trim();
        final entryBase = entryPath.split(RegExp(r'[\\/]')).last.toLowerCase();
        if (entryBase == targetBase) {
          return hash;
        }
      }
      return null;
    }

    final nonCommentLines = lines
        .map((l) => l.trim())
        .where((l) => l.isNotEmpty && !l.startsWith('#'))
        .toList();
    if (nonCommentLines.length == 1 &&
        _bareHashPattern.hasMatch(nonCommentLines.first)) {
      return nonCommentLines.first.toLowerCase();
    }
    return null;
  }

  /// Validates a redirect target, forbidding `https -> http` downgrades and
  /// enforcing [validateDownloadUrl] on the target.
  static Uri validateRedirectTarget(Uri currentUri, Uri nextUri) {
    if (currentUri.scheme.toLowerCase() == 'https' &&
        nextUri.scheme.toLowerCase() == 'http') {
      throw HttpException(
        'Refusing insecure HTTPS-to-HTTP redirect downgrade',
        uri: nextUri,
      );
    }
    return validateDownloadUrl(nextUri.toString());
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
        if (location == null ||
            location.isEmpty ||
            location.startsWith('-') ||
            _controlCharsPattern.hasMatch(location)) {
          throw HttpException(
            'Redirect response missing or invalid Location header (HTTP $status)',
            uri: currentUri,
          );
        }
        final nextUri = currentUri.resolve(location);
        currentUri = validateRedirectTarget(currentUri, nextUri);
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
      final bodyBytes = await _readResponseBytesWithCap(
        response,
        maxChecksumBytes,
      ).timeout(const Duration(seconds: 5));
      if (bodyBytes == null) return null;
      final body = utf8.decode(bodyBytes);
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

    if (coreStr.trim().isEmpty) {
      throw FormatException('Invalid version string: "$raw"');
    }
    final core = coreStr.split('.').map((part) {
      final cleaned = part.trim();
      if (!_numericSegmentPattern.hasMatch(cleaned)) {
        throw FormatException(
          'Invalid numeric version segment "$cleaned" in "$raw"',
        );
      }
      return int.parse(cleaned);
    }).toList();
    final preRelease = preStr.isEmpty
        ? const <String>[]
        : preStr
              .split('.')
              .map((part) => part.trim())
              .where((part) => part.isNotEmpty)
              .toList();

    return (core: core, preRelease: preRelease);
  }

  static Future<List<int>?> _readResponseBytesWithCap(
    HttpClientResponse response,
    int maxBytes,
  ) async {
    if (response.contentLength > maxBytes) {
      return null;
    }
    final builder = BytesBuilder(copy: false);
    var total = 0;
    await for (final chunk in response) {
      total += chunk.length;
      if (total > maxBytes) {
        return null;
      }
      builder.add(chunk);
    }
    return builder.takeBytes();
  }

  static bool _constantTimeEquals(String a, String b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
    }
    return diff == 0;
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
