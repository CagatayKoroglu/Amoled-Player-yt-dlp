import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// Metadata for a verified audio file stored inside the offline cache.
class CachedAudioEntry {
  final String videoId;
  final File file;
  final String mimeType;
  final int bytes;
  final DateTime lastAccessed;

  const CachedAudioEntry({
    required this.videoId,
    required this.file,
    required this.mimeType,
    required this.bytes,
    required this.lastAccessed,
  });
}

class _DiskEntry {
  final String videoId;
  final File file;
  final String ext;
  final int bytes;
  final DateTime lastModified;

  const _DiskEntry({
    required this.videoId,
    required this.file,
    required this.ext,
    required this.bytes,
    required this.lastModified,
  });
}

/// Bounded, path-traversal-safe offline audio cache with atomic writes and LRU
/// eviction.
///
/// Only `.webm` and `.m4a` files matching `^[A-Za-z0-9_-]{6,32}$` are stored
/// directly inside the cache directory. All downloads enforce HTTPS, reject
/// private/loopback hosts and control characters, validate every redirect hop
/// manually (up to [maxRedirects]), and cap individual files at
/// [maxSingleFileBytes].
class AudioCacheService {
  static const int defaultMaxBytes = 500 * 1024 * 1024; // 500 MiB
  static const int maxSingleFileBytes = 60 * 1024 * 1024; // 60 MiB
  static const int maxRedirects = 3;
  static const Duration connectionTimeout = Duration(seconds: 12);
  static const Duration requestTimeout = Duration(seconds: 25);
  static const String cacheSubdirName = 'audio_cache';

  static const Set<String> _allowedExtensions = {'.webm', '.m4a'};
  static const Set<int> _redirectStatuses = {301, 302, 303, 307, 308};
  static final RegExp _videoIdRegex = RegExp(r'^[A-Za-z0-9_-]{6,32}$');
  static final RegExp _controlCharsRegex = RegExp(r'[\x00-\x1f\x7f]');
  static final RegExp _encodedControlOrBackslashRegex = RegExp(
    r'%(?:0[0-9a-f]|1[0-9a-f]|5c|7f)',
    caseSensitive: false,
  );

  final Directory? _baseDirectory;
  final Future<Directory> Function()? _baseDirProvider;
  final HttpClient Function() _httpClientFactory;
  int _maxBytes;
  bool _initialized = false;

  AudioCacheService({
    Directory? baseDirectory,
    Future<Directory> Function()? baseDirProvider,
    int maxBytes = defaultMaxBytes,
    HttpClient Function()? httpClientFactory,
  }) : _baseDirectory = baseDirectory,
       _baseDirProvider = baseDirProvider,
       _maxBytes = maxBytes < 0 ? 0 : maxBytes,
       _httpClientFactory = httpClientFactory ?? HttpClient.new;

  /// Current cache storage limit in bytes (`0` disables caching).
  int get maxBytes => _maxBytes;

  /// Updates the cache storage limit and evicts oldest entries if over budget.
  Future<void> setMaxBytes(int bytes) async {
    _maxBytes = bytes < 0 ? 0 : bytes;
    await init();
    await evictToFit(_maxBytes);
  }

  /// Returns `true` if [videoId] passes strict identifier validation.
  static bool isValidVideoId(String videoId) => _videoIdRegex.hasMatch(videoId);

  /// Maps supported audio MIME types to safe file extensions (`.webm`/`.m4a`).
  static String? extensionForMimeType(String mimeType) {
    final base = mimeType.split(';').first.trim().toLowerCase();
    switch (base) {
      case 'audio/webm':
        return '.webm';
      case 'audio/mp4':
      case 'audio/m4a':
      case 'audio/x-m4a':
        return '.m4a';
      default:
        return null;
    }
  }

  /// Maps a cache file extension back to its MIME type.
  static String mimeTypeForExtension(String ext) {
    switch (ext.toLowerCase()) {
      case '.webm':
        return 'audio/webm';
      case '.m4a':
      default:
        return 'audio/mp4';
    }
  }

  /// Validates that [uri] uses `https://`, contains no control chars,
  /// backslashes, or userinfo, targets port 443 (or default), does not point
  /// at a private/local/link-local host, and satisfies optional [urlValidator].
  static bool isAllowedCacheUrl(
    Uri uri, {
    bool Function(Uri)? urlValidator,
  }) {
    final raw = uri.toString();
    if (raw.isEmpty ||
        _controlCharsRegex.hasMatch(raw) ||
        raw.contains('\\') ||
        _encodedControlOrBackslashRegex.hasMatch(raw)) {
      return false;
    }
    if (uri.scheme.toLowerCase() != 'https') return false;
    if (uri.host.isEmpty) return false;
    if (uri.userInfo.isNotEmpty) return false;
    if (uri.hasPort && uri.port != 443) return false;
    if (_isPrivateOrLocalHost(uri.host)) return false;
    if (urlValidator != null && !urlValidator(uri)) return false;
    return true;
  }

  static bool _isPrivateOrLocalHost(String host) {
    var clean = host.trim().toLowerCase();
    if (clean.startsWith('[') && clean.endsWith(']')) {
      clean = clean.substring(1, clean.length - 1);
    }
    if (clean.isEmpty ||
        clean == 'localhost' ||
        clean.endsWith('.localhost') ||
        clean.endsWith('.local')) {
      return true;
    }

    final addr = InternetAddress.tryParse(clean);
    if (addr == null) return false;

    if (addr.type == InternetAddressType.IPv4) {
      return _isDisallowedIpv4(addr.rawAddress);
    }

    if (addr.type == InternetAddressType.IPv6) {
      final b = addr.rawAddress;
      if (b.length != 16) return true;
      if (addr.isLoopback || addr.isLinkLocal || addr.isMulticast) return true;
      // Unspecified ::
      var allZero = true;
      for (final byte in b) {
        if (byte != 0) {
          allZero = false;
          break;
        }
      }
      if (allZero) return true;
      // Unique local fc00::/7
      if ((b[0] & 0xfe) == 0xfc) return true;
      // IPv4-mapped IPv6 ::ffff:a.b.c.d
      var isMappedV4 = true;
      for (var i = 0; i < 10; i++) {
        if (b[i] != 0) {
          isMappedV4 = false;
          break;
        }
      }
      if (isMappedV4 && b[10] == 0xff && b[11] == 0xff) {
        return _isDisallowedIpv4(b.sublist(12, 16));
      }
      return false;
    }

    return true;
  }

  static bool _isDisallowedIpv4(List<int> b) {
    if (b.length != 4) return true;
    final a = b[0];
    final c = b[1];
    if (a == 0) return true; // 0.0.0.0/8
    if (a == 10) return true; // 10.0.0.0/8
    if (a == 127) return true; // 127.0.0.0/8 loopback
    if (a == 169 && c == 254) return true; // 169.254.0.0/16 link-local
    if (a == 172 && c >= 16 && c <= 31) return true; // 172.16.0.0/12
    if (a == 192 && c == 168) return true; // 192.168.0.0/16
    if (a == 100 && c >= 64 && c <= 127) return true; // 100.64.0.0/10 CGNAT
    if (a >= 224) return true; // multicast & reserved
    return false;
  }

  /// Ensures the cache directory exists and removes orphaned `.part` files.
  Future<void> init() async {
    final dir = await _resolveBaseDir(create: true);
    await _cleanupPartFiles(dir);
    _initialized = true;
  }

  Future<void> _ensureInitialized() async {
    if (!_initialized) {
      await init();
    }
  }

  Future<Directory> _resolveBaseDir({required bool create}) async {
    final Directory dir;
    if (_baseDirectory != null) {
      dir = _baseDirectory;
    } else if (_baseDirProvider != null) {
      dir = await _baseDirProvider();
    } else {
      final supportDir = await getApplicationSupportDirectory();
      dir = Directory(p.join(supportDir.path, cacheSubdirName));
    }
    if (create && !await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  String _canonicalDirPath(Directory dir) {
    try {
      return p.normalize(dir.resolveSymbolicLinksSync());
    } catch (_) {
      return p.normalize(dir.absolute.path);
    }
  }

  bool _isConfinedRegularFile(String canonicalBase, File candidate) {
    try {
      final type = FileSystemEntity.typeSync(
        candidate.path,
        followLinks: false,
      );
      if (type != FileSystemEntityType.file) return false;
      final canonicalFile = p.normalize(candidate.resolveSymbolicLinksSync());
      if (!p.isWithin(canonicalBase, canonicalFile)) return false;
      return p.equals(p.dirname(canonicalFile), canonicalBase);
    } catch (_) {
      return false;
    }
  }

  Future<void> _cleanupPartFiles(Directory dir) async {
    if (!await dir.exists()) return;
    final canonicalBase = _canonicalDirPath(dir);
    try {
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is! File) continue;
        final name = p.basename(entity.path).toLowerCase();
        if (!name.endsWith('.part')) continue;
        if (_isConfinedRegularFile(canonicalBase, entity)) {
          await _deleteQuietly(entity);
        }
      }
    } catch (_) {}
  }

  /// Looks up a cached audio entry for [videoId], updating its LRU timestamp.
  Future<CachedAudioEntry?> getCached(String videoId) async {
    if (!isValidVideoId(videoId) || _maxBytes <= 0) return null;
    await _ensureInitialized();
    final dir = await _resolveBaseDir(create: false);
    if (!await dir.exists()) return null;
    final canonicalBase = _canonicalDirPath(dir);

    _DiskEntry? best;
    for (final ext in _allowedExtensions) {
      final candidate = File(p.join(dir.path, '$videoId$ext'));
      if (!_isConfinedRegularFile(canonicalBase, candidate)) continue;
      try {
        final stat = await candidate.stat();
        if (stat.size <= 0 || stat.size > maxSingleFileBytes) {
          await _deleteQuietly(candidate);
          continue;
        }
        final entry = _DiskEntry(
          videoId: videoId,
          file: candidate,
          ext: ext,
          bytes: stat.size,
          lastModified: stat.modified,
        );
        if (best == null || entry.lastModified.isAfter(best.lastModified)) {
          best = entry;
        }
      } catch (_) {}
    }
    if (best == null) return null;

    final now = DateTime.now();
    try {
      await best.file.setLastModified(now);
    } catch (_) {}

    return CachedAudioEntry(
      videoId: best.videoId,
      file: best.file,
      mimeType: mimeTypeForExtension(best.ext),
      bytes: best.bytes,
      lastAccessed: now,
    );
  }

  /// Checks whether [videoId] currently has a valid non-empty cached file
  /// without mutating LRU order.
  Future<bool> isCached(String videoId) async {
    if (!isValidVideoId(videoId) || _maxBytes <= 0) return false;
    await _ensureInitialized();
    final dir = await _resolveBaseDir(create: false);
    if (!await dir.exists()) return false;
    final canonicalBase = _canonicalDirPath(dir);

    for (final ext in _allowedExtensions) {
      final candidate = File(p.join(dir.path, '$videoId$ext'));
      if (!_isConfinedRegularFile(canonicalBase, candidate)) continue;
      try {
        final stat = await candidate.stat();
        if (stat.size > 0 && stat.size <= maxSingleFileBytes) {
          return true;
        }
      } catch (_) {}
    }
    return false;
  }

  /// Downloads [url] atomically into the cache for [videoId].
  ///
  /// Enforces HTTPS, optional [urlValidator], private-host blocking, manual
  /// redirect validation (up to [maxRedirects]), [maxSingleFileBytes] (60 MiB),
  /// and LRU eviction both before and after writing.
  Future<CachedAudioEntry?> cacheStreamFromUrl(
    String videoId,
    Uri url, {
    required String mimeType,
    String? userAgent,
    bool Function(Uri)? urlValidator,
    void Function(double)? onProgress,
  }) async {
    if (!isValidVideoId(videoId)) return null;
    final ext = extensionForMimeType(mimeType);
    if (ext == null) return null;
    if (_maxBytes <= 0) return null;
    if (!isAllowedCacheUrl(url, urlValidator: urlValidator)) return null;

    await _ensureInitialized();
    final dir = await _resolveBaseDir(create: true);
    final canonicalBase = _canonicalDirPath(dir);
    final effectiveFileCap =
        maxSingleFileBytes < _maxBytes ? maxSingleFileBytes : _maxBytes;

    // Pre-write cleanup and budget check.
    await evictToFit(_maxBytes);

    final client = _httpClientFactory()
      ..autoUncompress = false
      ..connectionTimeout = connectionTimeout;

    File? partFile;
    try {
      final response = await _getWithValidatedRedirects(
        client,
        url,
        userAgent: userAgent,
        urlValidator: urlValidator,
      ).timeout(requestTimeout);

      if (response.statusCode != HttpStatus.ok) {
        await response.drain<void>();
        return null;
      }

      final totalBytes = response.contentLength;
      if (totalBytes > effectiveFileCap) {
        await response.drain<void>();
        return null;
      }

      // Evict older entries BEFORE writing so disk usage stays bounded.
      if (totalBytes > 0 && _maxBytes > totalBytes) {
        await evictToFit(_maxBytes - totalBytes);
      }

      final nonce = Random.secure()
          .nextInt(0x1000000)
          .toRadixString(16)
          .padLeft(6, '0');
      partFile = File(p.join(dir.path, '$videoId.$nonce.part'));
      final normalizedPart = p.normalize(partFile.absolute.path);
      if (!p.isWithin(canonicalBase, normalizedPart) ||
          !p.equals(p.dirname(normalizedPart), canonicalBase)) {
        await response.drain<void>();
        return null;
      }

      final sink = partFile.openWrite();
      var receivedBytes = 0;
      try {
        await for (final chunk in response.timeout(requestTimeout)) {
          if (chunk.isEmpty) continue;
          receivedBytes += chunk.length;
          if (receivedBytes > effectiveFileCap) {
            await sink.close();
            await _deleteQuietly(partFile);
            return null;
          }
          sink.add(chunk);
          if (totalBytes > 0) {
            onProgress?.call((receivedBytes / totalBytes).clamp(0.0, 1.0));
          } else {
            onProgress?.call(0.0);
          }
        }
        await sink.flush();
      } finally {
        await sink.close();
      }

      if (receivedBytes <= 0) {
        await _deleteQuietly(partFile);
        return null;
      }

      final targetFile = File(p.join(dir.path, '$videoId$ext'));
      final normalizedTarget = p.normalize(targetFile.absolute.path);
      if (!p.isWithin(canonicalBase, normalizedTarget) ||
          !p.equals(p.dirname(normalizedTarget), canonicalBase)) {
        await _deleteQuietly(partFile);
        return null;
      }

      // Atomic rename into final path.
      await _replaceFileAtomically(partFile, targetFile);
      partFile = null; // renamed successfully

      final now = DateTime.now();
      try {
        await targetFile.setLastModified(now);
      } catch (_) {}

      // Remove sibling extension for the same videoId if present.
      for (final otherExt in _allowedExtensions) {
        if (otherExt == ext) continue;
        final sibling = File(p.join(dir.path, '$videoId$otherExt'));
        if (_isConfinedRegularFile(canonicalBase, sibling)) {
          await _deleteQuietly(sibling);
        }
      }

      // Enforce LRU eviction AFTER writing.
      await evictToFit(_maxBytes);

      if (!_isConfinedRegularFile(canonicalBase, targetFile)) {
        return null;
      }

      onProgress?.call(1.0);
      return CachedAudioEntry(
        videoId: videoId,
        file: targetFile,
        mimeType: mimeTypeForExtension(ext),
        bytes: receivedBytes,
        lastAccessed: now,
      );
    } catch (_) {
      if (partFile != null) {
        await _deleteQuietly(partFile);
      }
      return null;
    } finally {
      client.close(force: true);
    }
  }

  Future<void> _replaceFileAtomically(File source, File destination) async {
    try {
      await source.rename(destination.path);
    } on FileSystemException {
      if (await destination.exists()) {
        await destination.delete();
      }
      await source.rename(destination.path);
    }
  }

  Future<HttpClientResponse> _getWithValidatedRedirects(
    HttpClient client,
    Uri initialUri, {
    String? userAgent,
    bool Function(Uri)? urlValidator,
  }) async {
    var currentUri = initialUri;
    for (var hop = 0; hop <= maxRedirects; hop++) {
      if (!isAllowedCacheUrl(currentUri, urlValidator: urlValidator)) {
        throw ArgumentError.value(
          currentUri.toString(),
          'url',
          'Blocked unsafe cache URL.',
        );
      }
      final request = await client.getUrl(currentUri);
      request.followRedirects = false;
      if (userAgent != null &&
          userAgent.isNotEmpty &&
          !_controlCharsRegex.hasMatch(userAgent)) {
        request.headers.set(HttpHeaders.userAgentHeader, userAgent);
      }
      final response = await request.close();
      if (!_redirectStatuses.contains(response.statusCode)) {
        return response;
      }
      await response.drain<void>();
      if (hop == maxRedirects) {
        throw StateError('Too many redirects while caching audio.');
      }
      final location = response.headers.value(HttpHeaders.locationHeader);
      if (location == null ||
          location.trim().isEmpty ||
          _controlCharsRegex.hasMatch(location)) {
        throw StateError('Invalid redirect location header.');
      }
      final nextUri = currentUri.resolve(location.trim());
      if (!isAllowedCacheUrl(nextUri, urlValidator: urlValidator)) {
        throw StateError('Redirect target rejected by URL validator.');
      }
      currentUri = nextUri;
    }
    throw StateError('Redirect loop detected.');
  }

  Future<List<_DiskEntry>> _listEntries(Directory dir) async {
    if (!await dir.exists()) return const [];
    final canonicalBase = _canonicalDirPath(dir);
    final entries = <_DiskEntry>[];

    await for (final entity in dir.list(followLinks: false)) {
      if (entity is! File) continue;
      if (!_isConfinedRegularFile(canonicalBase, entity)) continue;
      final base = p.basename(entity.path);
      final ext = p.extension(base).toLowerCase();
      if (!_allowedExtensions.contains(ext)) continue;
      final videoId = p.basenameWithoutExtension(base);
      if (!isValidVideoId(videoId)) continue;
      try {
        final stat = await entity.stat();
        if (stat.size <= 0) {
          await _deleteQuietly(entity);
          continue;
        }
        entries.add(
          _DiskEntry(
            videoId: videoId,
            file: entity,
            ext: ext,
            bytes: stat.size,
            lastModified: stat.modified,
          ),
        );
      } catch (_) {}
    }
    return entries;
  }

  /// Returns total size in bytes of all valid cached audio files.
  Future<int> getTotalBytes() async {
    await _ensureInitialized();
    final dir = await _resolveBaseDir(create: false);
    final entries = await _listEntries(dir);
    var total = 0;
    for (final entry in entries) {
      total += entry.bytes;
    }
    return total;
  }

  /// Returns the number of valid cached audio files.
  Future<int> getEntryCount() async {
    await _ensureInitialized();
    final dir = await _resolveBaseDir(create: false);
    final entries = await _listEntries(dir);
    return entries.length;
  }

  /// Removes any cached audio file(s) for [videoId].
  Future<bool> remove(String videoId) async {
    if (!isValidVideoId(videoId)) return false;
    await _ensureInitialized();
    final dir = await _resolveBaseDir(create: false);
    if (!await dir.exists()) return false;
    final canonicalBase = _canonicalDirPath(dir);
    var removed = false;
    for (final ext in _allowedExtensions) {
      final candidate = File(p.join(dir.path, '$videoId$ext'));
      if (_isConfinedRegularFile(canonicalBase, candidate)) {
        try {
          await candidate.delete();
          removed = true;
        } catch (_) {}
      }
    }
    return removed;
  }

  /// Deletes all cached audio files and orphaned `.part` files.
  Future<void> clear() async {
    await _ensureInitialized();
    final dir = await _resolveBaseDir(create: false);
    if (!await dir.exists()) return;
    await _cleanupPartFiles(dir);
    final entries = await _listEntries(dir);
    for (final entry in entries) {
      await _deleteQuietly(entry.file);
    }
  }

  /// Cleans orphan `.part` files and evicts least-recently-used entries until
  /// total cache usage is at or below [limitBytes].
  Future<void> evictToFit(int limitBytes) async {
    await _ensureInitialized();
    final dir = await _resolveBaseDir(create: false);
    if (!await dir.exists()) return;
    await _cleanupPartFiles(dir);

    final entries = await _listEntries(dir);
    if (entries.isEmpty) return;

    final clampedLimit = limitBytes < 0 ? 0 : limitBytes;
    if (clampedLimit == 0) {
      for (final entry in entries) {
        await _deleteQuietly(entry.file);
      }
      return;
    }

    var totalBytes = 0;
    for (final entry in entries) {
      totalBytes += entry.bytes;
    }
    if (totalBytes <= clampedLimit) return;

    // Oldest lastModified first; tie-break by path for deterministic eviction.
    entries.sort((a, b) {
      final timeCmp = a.lastModified.compareTo(b.lastModified);
      if (timeCmp != 0) return timeCmp;
      return a.file.path.compareTo(b.file.path);
    });

    for (final entry in entries) {
      if (totalBytes <= clampedLimit) break;
      await _deleteQuietly(entry.file);
      totalBytes -= entry.bytes;
    }
  }

  Future<void> _deleteQuietly(File file) async {
    try {
      if (await file.exists()) {
        await file.delete();
      }
    } catch (_) {}
  }
}
