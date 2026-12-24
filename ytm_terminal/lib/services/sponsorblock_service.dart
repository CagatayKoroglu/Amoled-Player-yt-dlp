import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;

/// Behavior mode for SponsorBlock segment handling during playback.
enum SponsorBlockMode { off, prompt, auto }

/// Parses a persisted string preference into a [SponsorBlockMode].
SponsorBlockMode parseSponsorBlockMode(
  String? raw, {
  SponsorBlockMode defaultValue = SponsorBlockMode.prompt,
}) {
  final cleaned = (raw ?? '').trim().toLowerCase();
  switch (cleaned) {
    case 'off':
    case '0':
    case 'false':
    case 'disabled':
      return SponsorBlockMode.off;
    case 'prompt':
    case 'ask':
      return SponsorBlockMode.prompt;
    case 'auto':
    case 'skip':
      return SponsorBlockMode.auto;
    default:
      return defaultValue;
  }
}

/// A validated skip segment returned by SponsorBlock for a specific video.
class SkipSegment {
  final String uuid;
  final String category;
  final Duration start;
  final Duration end;

  const SkipSegment({
    required this.uuid,
    required this.category,
    required this.start,
    required this.end,
  });

  Duration get duration => end - start;

  /// Human-readable short Turkish label for UI prompt pills.
  String get displayLabel {
    switch (category) {
      case 'music_offtopic':
        return 'Müzik Dışı';
      case 'sponsor':
        return 'Sponsor';
      case 'intro':
        return 'Giriş';
      case 'outro':
        return 'Çıkış';
      case 'interaction':
        return 'Hatırlatma';
      case 'selfpromo':
        return 'Tanıtım';
      default:
        return category;
    }
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is SkipSegment &&
        other.uuid == uuid &&
        other.category == category &&
        other.start == start &&
        other.end == end;
  }

  @override
  int get hashCode => Object.hash(uuid, category, start, end);

  @override
  String toString() =>
      'SkipSegment(uuid: $uuid, category: $category, start: $start, end: $end)';
}

class _SponsorCacheEntry {
  final List<SkipSegment> segments;
  final DateTime fetchedAt;

  const _SponsorCacheEntry({
    required this.segments,
    required this.fetchedAt,
  });
}

/// Privacy-preserving SponsorBlock client using 4-hex-char SHA-256 k-anonymity.
///
/// The full `videoId` is never sent over the network; only the first 4 lowercase
/// hex characters of `sha256(videoId)` are transmitted, and exact `videoID`
/// matching happens strictly client-side.
class SponsorBlockService {
  static const String apiHost = 'api.sponsor.ajay.app';
  static const int hashPrefixLength = 4;
  static const int maxResponseBytes = 64 * 1024; // 64 KB
  static const int maxSegmentsPerVideo = 20;
  static const int maxCacheEntries = 50;
  static const Duration requestTimeout = Duration(seconds: 4);
  static const Duration cacheTtl = Duration(hours: 1);
  static const List<String> defaultCategories = ['music_offtopic', 'sponsor'];

  static const double _maxSegmentSeconds = 86400.0; // 24 hours sanity cap
  static final RegExp _videoIdRegex = RegExp(r'^[A-Za-z0-9_-]{6,32}$');
  static final RegExp _categoryRegex = RegExp(r'^[a-z0-9_]{1,32}$');
  static final RegExp _controlCharsRegex = RegExp(r'[\x00-\x1f\x7f]');

  final http.Client _client;
  final bool _ownsClient;
  final DateTime Function() _nowProvider;
  final LinkedHashMap<String, _SponsorCacheEntry> _cache =
      LinkedHashMap<String, _SponsorCacheEntry>();

  SponsorBlockService({
    http.Client? httpClient,
    DateTime Function()? nowProvider,
  }) : _client = httpClient ?? http.Client(),
       _ownsClient = httpClient == null,
       _nowProvider = nowProvider ?? DateTime.now;

  /// Returns `true` if [videoId] matches the strict YouTube ID pattern.
  static bool isValidVideoId(String videoId) => _videoIdRegex.hasMatch(videoId);

  /// Computes the 4-hex-char lowercase SHA-256 prefix for k-anonymity lookup.
  static String hashPrefixForVideoId(String videoId) {
    final digest = sha256.convert(utf8.encode(videoId)).toString().toLowerCase();
    return digest.substring(0, hashPrefixLength);
  }

  /// Sorts, deduplicates, merges overlapping segments, and caps count at
  /// [maxSegmentsPerVideo].
  static List<SkipSegment> mergeSegments(List<SkipSegment> raw) {
    final valid = <SkipSegment>[];
    for (final seg in raw) {
      if (seg.uuid.isEmpty ||
          seg.category.isEmpty ||
          seg.start < Duration.zero ||
          seg.end <= seg.start) {
        continue;
      }
      valid.add(seg);
    }
    if (valid.isEmpty) return const [];

    valid.sort((a, b) {
      final startCmp = a.start.compareTo(b.start);
      if (startCmp != 0) return startCmp;
      final endCmp = b.end.compareTo(a.end);
      if (endCmp != 0) return endCmp;
      return a.uuid.compareTo(b.uuid);
    });

    final seenUuids = <String>{};
    final merged = <SkipSegment>[];
    for (final seg in valid) {
      if (!seenUuids.add(seg.uuid)) continue;
      if (merged.isEmpty) {
        merged.add(seg);
        continue;
      }
      final prev = merged.last;
      if (seg.start <= prev.end) {
        if (seg.end > prev.end) {
          merged[merged.length - 1] = SkipSegment(
            uuid: prev.uuid,
            category: prev.category,
            start: prev.start,
            end: seg.end,
          );
        }
      } else {
        if (merged.length >= maxSegmentsPerVideo) break;
        merged.add(seg);
      }
    }
    return List<SkipSegment>.unmodifiable(merged);
  }

  /// Returns the first unskipped segment active at [position], or `null`.
  static SkipSegment? activeSegmentAt(
    List<SkipSegment> segments,
    Duration position,
    Set<String> skippedUuids,
  ) {
    if (segments.isEmpty || position < Duration.zero) return null;
    for (final seg in segments) {
      if (skippedUuids.contains(seg.uuid)) continue;
      if (position >= seg.start && position < seg.end) {
        return seg;
      }
    }
    return null;
  }

  /// Fetches and caches validated skip segments for [videoId].
  ///
  /// Fails open by returning an empty list on invalid IDs, network failures,
  /// timeouts, redirects, oversized responses (> 64 KB), or parse errors.
  Future<List<SkipSegment>> fetchSegments(
    String videoId, {
    List<String> categories = defaultCategories,
    bool forceRefresh = false,
  }) async {
    if (!isValidVideoId(videoId)) return const [];

    final normalizedCategories = categories
        .map((c) => c.trim().toLowerCase())
        .where((c) => _categoryRegex.hasMatch(c))
        .toSet()
        .toList()
      ..sort();
    if (normalizedCategories.isEmpty) return const [];

    final cacheKey = '$videoId|${normalizedCategories.join(',')}';
    final now = _nowProvider();

    if (!forceRefresh) {
      final cached = _getFromCache(cacheKey, now);
      if (cached != null) return cached;
    }

    final prefix = hashPrefixForVideoId(videoId);
    final uri = Uri.https(
      apiHost,
      '/api/skipSegments/$prefix',
      {'categories': jsonEncode(normalizedCategories)},
    );

    if (uri.scheme != 'https' ||
        uri.host != apiHost ||
        uri.userInfo.isNotEmpty ||
        (uri.hasPort && uri.port != 443)) {
      return const [];
    }

    try {
      final request = http.Request('GET', uri)
        ..followRedirects = false
        ..headers['Accept'] = 'application/json';

      final response = await _client.send(request).timeout(requestTimeout);

      if (response.statusCode == 404) {
        _putInCache(cacheKey, const [], now);
        return const [];
      }
      if (response.statusCode != 200) {
        return const [];
      }
      if (response.contentLength != null &&
          response.contentLength! > maxResponseBytes) {
        return const [];
      }

      final bytes = await _readWithCap(response.stream, maxResponseBytes)
          .timeout(requestTimeout);
      if (bytes == null) return const [];

      final decoded = jsonDecode(utf8.decode(bytes));
      if (decoded is! List) return const [];

      final allowedCategorySet = normalizedCategories.toSet();
      final extracted = <SkipSegment>[];

      for (final entry in decoded) {
        if (entry is! Map) continue;
        // Strict client-side k-anonymity exact match.
        if (entry['videoID'] != videoId) continue;
        final rawSegments = entry['segments'];
        if (rawSegments is! List) continue;

        for (final rawSeg in rawSegments) {
          if (rawSeg is! Map) continue;
          final parsed = _parseSegment(rawSeg, allowedCategorySet);
          if (parsed != null) {
            extracted.add(parsed);
          }
        }
      }

      final merged = mergeSegments(extracted);
      _putInCache(cacheKey, merged, now);
      return merged;
    } catch (_) {
      // Fail open: never interrupt playback for SponsorBlock failures.
      return const [];
    }
  }

  SkipSegment? _parseSegment(
    Map<dynamic, dynamic> rawSeg,
    Set<String> allowedCategories,
  ) {
    final uuidRaw = rawSeg['UUID'];
    if (uuidRaw is! String) return null;
    if (_controlCharsRegex.hasMatch(uuidRaw)) return null;
    final uuid = uuidRaw.trim();
    if (uuid.isEmpty || uuid.length > 128) {
      return null;
    }

    final catRaw = rawSeg['category'];
    if (catRaw is! String) return null;
    final category = catRaw.trim().toLowerCase();
    if (!allowedCategories.contains(category)) return null;

    final segmentBounds = rawSeg['segment'];
    if (segmentBounds is! List || segmentBounds.length < 2) return null;

    final startRaw = segmentBounds[0];
    final endRaw = segmentBounds[1];
    if (startRaw is! num || endRaw is! num) return null;

    final startSec = startRaw.toDouble();
    final endSec = endRaw.toDouble();
    if (!startSec.isFinite ||
        !endSec.isFinite ||
        startSec < 0 ||
        endSec <= startSec ||
        endSec > _maxSegmentSeconds) {
      return null;
    }

    final startMs = (startSec * 1000).round();
    final endMs = (endSec * 1000).round();
    if (startMs < 0 || endMs <= startMs) return null;

    return SkipSegment(
      uuid: uuid,
      category: category,
      start: Duration(milliseconds: startMs),
      end: Duration(milliseconds: endMs),
    );
  }

  Future<Uint8List?> _readWithCap(
    Stream<List<int>> stream,
    int maxBytes,
  ) async {
    final builder = BytesBuilder(copy: false);
    var total = 0;
    await for (final chunk in stream) {
      if (chunk.isEmpty) continue;
      total += chunk.length;
      if (total > maxBytes) {
        return null;
      }
      builder.add(chunk);
    }
    return builder.takeBytes();
  }

  List<SkipSegment>? _getFromCache(String key, DateTime now) {
    final entry = _cache.remove(key);
    if (entry == null) return null;
    if (now.difference(entry.fetchedAt) >= cacheTtl ||
        now.isBefore(entry.fetchedAt)) {
      return null;
    }
    // Re-insert at tail to mark as most recently used.
    _cache[key] = entry;
    return entry.segments;
  }

  void _putInCache(String key, List<SkipSegment> segments, DateTime now) {
    _cache.remove(key);
    while (_cache.length >= maxCacheEntries) {
      _cache.remove(_cache.keys.first);
    }
    _cache[key] = _SponsorCacheEntry(segments: segments, fetchedAt: now);
  }

  /// Clears all cached SponsorBlock responses.
  void clearCache() => _cache.clear();

  /// Closes the underlying HTTP client if created by this service.
  void dispose() {
    if (_ownsClient) {
      _client.close();
    }
  }
}
