import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

/// A single timestamped line from a synced LRC lyrics file.
class LyricLine {
  final Duration time;
  final String text;

  const LyricLine({
    required this.time,
    required this.text,
  });

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is LyricLine && other.time == time && other.text == text;
  }

  @override
  int get hashCode => Object.hash(time, text);

  @override
  String toString() => 'LyricLine(time: $time, text: $text)';
}

/// Lyrics lookup result returned by [LyricsService].
class LyricsResult {
  final String trackTitle;
  final String artistName;
  final List<LyricLine> syncedLines;
  final String? plainLyrics;

  const LyricsResult({
    required this.trackTitle,
    required this.artistName,
    this.syncedLines = const [],
    this.plainLyrics,
  });

  bool get isSynced => syncedLines.isNotEmpty;

  bool get isEmpty =>
      syncedLines.isEmpty &&
      (plainLyrics == null || plainLyrics!.trim().isEmpty);
}

class _IndexedLyricLine {
  final int index;
  final LyricLine line;

  const _IndexedLyricLine(this.index, this.line);
}

class _LyricsCacheEntry {
  final LyricsResult? result;

  const _LyricsCacheEntry(this.result);
}

/// On-demand lyrics client backed by `https://lrclib.net`.
///
/// Queries `/api/get` first and falls back to `/api/search` matching the
/// closest duration within ±[durationMatchTolerance] (4 seconds).
class LyricsService {
  static const String apiHost = 'lrclib.net';
  static const int maxResponseBytes = 512 * 1024; // 512 KB
  static const int maxCacheEntries = 30;
  static const Duration requestTimeout = Duration(seconds: 5);
  static const Duration durationMatchTolerance = Duration(seconds: 4);
  static const String _userAgent =
      'ytm-terminal/1.5.0 (https://github.com/CagatayKoroglu/Amoled-Player-yt-dlp)';

  static final RegExp _lineSplitRegex = RegExp(r'\r?\n');
  static final RegExp _leadingTagsRegex = RegExp(
    r'^((?:\[\d{1,3}:\d{2}(?:[.:]\d{1,3})?\])+)(.*)$',
  );
  static final RegExp _tagRegex = RegExp(
    r'\[(\d{1,3}):(\d{2})(?:[.:](\d{1,3}))?\]',
  );

  final http.Client _client;
  final bool _ownsClient;
  final LinkedHashMap<String, _LyricsCacheEntry> _cache =
      LinkedHashMap<String, _LyricsCacheEntry>();

  LyricsService({http.Client? httpClient})
      : _client = httpClient ?? http.Client(),
        _ownsClient = httpClient == null;

  /// Parses an LRC string into sorted [LyricLine] entries.
  ///
  /// Supports `[mm:ss.xx]`, `[mm:ss.xxx]`, `[mm:ss]`, and multiple timestamps
  /// on a single line (e.g. `[00:10.00][01:20.00]Chorus`). Metadata tags
  /// (`[ar:...]`, `[ti:...]`, `[offset:...]`) and malformed lines are ignored.
  static List<LyricLine> parseLrc(String lrc) {
    if (lrc.isEmpty) return const [];
    final indexed = <_IndexedLyricLine>[];
    var seq = 0;

    for (final rawLine in lrc.split(_lineSplitRegex)) {
      final line = rawLine.trim();
      if (line.isEmpty) continue;
      final match = _leadingTagsRegex.firstMatch(line);
      if (match == null) continue;

      final tagsPart = match.group(1)!;
      final text = (match.group(2) ?? '').trim();
      if (text.isEmpty) continue;

      for (final tag in _tagRegex.allMatches(tagsPart)) {
        final min = int.tryParse(tag.group(1)!);
        final sec = int.tryParse(tag.group(2)!);
        if (min == null || sec == null || min < 0 || sec < 0 || sec >= 60) {
          continue;
        }
        var millis = 0;
        final frac = tag.group(3);
        if (frac != null && frac.isNotEmpty) {
          final parsedFrac = int.tryParse(frac);
          if (parsedFrac == null || parsedFrac < 0) continue;
          if (frac.length == 1) {
            millis = parsedFrac * 100;
          } else if (frac.length == 2) {
            millis = parsedFrac * 10;
          } else {
            millis = parsedFrac;
          }
        }
        indexed.add(
          _IndexedLyricLine(
            seq++,
            LyricLine(
              time: Duration(minutes: min, seconds: sec, milliseconds: millis),
              text: text,
            ),
          ),
        );
      }
    }

    if (indexed.isEmpty) return const [];
    indexed.sort((a, b) {
      final timeCmp = a.line.time.compareTo(b.line.time);
      if (timeCmp != 0) return timeCmp;
      return a.index.compareTo(b.index);
    });
    return List<LyricLine>.unmodifiable(indexed.map((e) => e.line));
  }

  /// Binary searches sorted [lines] for the active lyric index at [position].
  ///
  /// Runs in O(log n) and returns `-1` when [lines] is empty or [position]
  /// precedes the first lyric timestamp.
  static int activeLineIndex(List<LyricLine> lines, Duration position) {
    if (lines.isEmpty || position < lines.first.time) return -1;
    var low = 0;
    var high = lines.length - 1;
    var result = -1;
    while (low <= high) {
      final mid = (low + high) >> 1;
      if (lines[mid].time <= position) {
        result = mid;
        low = mid + 1;
      } else {
        high = mid - 1;
      }
    }
    return result;
  }

  /// Fetches lyrics on demand from `https://lrclib.net`.
  ///
  /// Tries `/api/get` first, then falls back to `/api/search` matching the
  /// closest duration within ±[durationMatchTolerance] when [duration] is
  /// supplied. Returns `null` on miss or error.
  Future<LyricsResult?> fetchLyrics({
    required String title,
    required String artist,
    Duration? duration,
    bool forceRefresh = false,
  }) async {
    final cleanTitle = title.trim();
    final cleanArtist = artist.trim();
    if (cleanTitle.isEmpty) return null;

    final durationSec =
        (duration != null && duration.inSeconds > 0) ? duration.inSeconds : null;
    final cacheKey =
        '${cleanTitle.toLowerCase()}|${cleanArtist.toLowerCase()}|${durationSec ?? -1}';

    if (!forceRefresh && _cache.containsKey(cacheKey)) {
      final cached = _cache.remove(cacheKey)!;
      _cache[cacheKey] = cached;
      return cached.result;
    }

    final getParams = <String, String>{
      'track_name': cleanTitle,
      if (cleanArtist.isNotEmpty) 'artist_name': cleanArtist,
      if (durationSec != null) 'duration': durationSec.toString(),
    };
    final getUri = Uri.https(apiHost, '/api/get', getParams);

    final getResponse = await _sendJsonRequest(getUri);
    if (getResponse.hadFatalError) {
      return null;
    }
    if (getResponse.statusCode == 200 && getResponse.decoded is Map) {
      final parsed = _parseLyricsMap(
        getResponse.decoded as Map<dynamic, dynamic>,
        fallbackTitle: cleanTitle,
        fallbackArtist: cleanArtist,
      );
      if (parsed != null && !parsed.isEmpty) {
        _putInCache(cacheKey, parsed);
        return parsed;
      }
    }

    // Fallback to /api/search when /api/get returns 404 or empty lyrics.
    final searchParams = <String, String>{
      if (cleanArtist.isNotEmpty) ...{
        'track_name': cleanTitle,
        'artist_name': cleanArtist,
      } else
        'q': cleanTitle,
    };
    final searchUri = Uri.https(apiHost, '/api/search', searchParams);
    final searchResponse = await _sendJsonRequest(searchUri);
    if (searchResponse.hadFatalError) {
      return null;
    }
    if (searchResponse.statusCode == 200 && searchResponse.decoded is List) {
      final best = _selectBestSearchMatch(
        searchResponse.decoded as List<dynamic>,
        targetDurationSec: durationSec,
        fallbackTitle: cleanTitle,
        fallbackArtist: cleanArtist,
      );
      _putInCache(cacheKey, best);
      return best;
    }

    if (searchResponse.statusCode == 404) {
      _putInCache(cacheKey, null);
    }
    return null;
  }

  LyricsResult? _selectBestSearchMatch(
    List<dynamic> candidates, {
    required int? targetDurationSec,
    required String fallbackTitle,
    required String fallbackArtist,
  }) {
    LyricsResult? bestSynced;
    double bestSyncedDelta = double.infinity;
    LyricsResult? bestPlain;
    double bestPlainDelta = double.infinity;

    for (final raw in candidates) {
      if (raw is! Map) continue;
      final parsed = _parseLyricsMap(
        raw,
        fallbackTitle: fallbackTitle,
        fallbackArtist: fallbackArtist,
      );
      if (parsed == null || parsed.isEmpty) continue;

      if (targetDurationSec != null) {
        final rawDur = raw['duration'];
        if (rawDur is! num) continue;
        final candDur = rawDur.toDouble();
        if (!candDur.isFinite || candDur <= 0) continue;
        final delta = (candDur - targetDurationSec).abs();
        if (delta > durationMatchTolerance.inSeconds) continue;

        if (parsed.isSynced) {
          if (delta < bestSyncedDelta) {
            bestSyncedDelta = delta;
            bestSynced = parsed;
          }
        } else {
          if (delta < bestPlainDelta) {
            bestPlainDelta = delta;
            bestPlain = parsed;
          }
        }
      } else {
        if (parsed.isSynced && bestSynced == null) {
          bestSynced = parsed;
        } else if (!parsed.isSynced && bestPlain == null) {
          bestPlain = parsed;
        }
      }
    }

    return bestSynced ?? bestPlain;
  }

  LyricsResult? _parseLyricsMap(
    Map<dynamic, dynamic> raw, {
    required String fallbackTitle,
    required String fallbackArtist,
  }) {
    final trackTitle = (raw['trackName'] is String &&
            (raw['trackName'] as String).trim().isNotEmpty)
        ? (raw['trackName'] as String).trim()
        : fallbackTitle;
    final artistName = (raw['artistName'] is String &&
            (raw['artistName'] as String).trim().isNotEmpty)
        ? (raw['artistName'] as String).trim()
        : fallbackArtist;

    final syncedRaw = raw['syncedLyrics'];
    final syncedLines = (syncedRaw is String && syncedRaw.trim().isNotEmpty)
        ? parseLrc(syncedRaw)
        : const <LyricLine>[];

    final plainRaw = raw['plainLyrics'];
    final plainLyrics = (plainRaw is String && plainRaw.trim().isNotEmpty)
        ? plainRaw.trim()
        : null;

    if (syncedLines.isEmpty && plainLyrics == null) return null;
    return LyricsResult(
      trackTitle: trackTitle,
      artistName: artistName,
      syncedLines: syncedLines,
      plainLyrics: plainLyrics,
    );
  }

  Future<_JsonResponse> _sendJsonRequest(Uri uri) async {
    if (uri.scheme != 'https' ||
        uri.host != apiHost ||
        uri.userInfo.isNotEmpty ||
        (uri.hasPort && uri.port != 443)) {
      return const _JsonResponse(hadFatalError: true);
    }

    try {
      final request = http.Request('GET', uri)
        ..followRedirects = false
        ..headers['Accept'] = 'application/json'
        ..headers['User-Agent'] = _userAgent;

      final response = await _client.send(request).timeout(requestTimeout);
      if (response.statusCode == 404) {
        return const _JsonResponse(statusCode: 404);
      }
      if (response.statusCode != 200) {
        return _JsonResponse(
          statusCode: response.statusCode,
          hadFatalError: response.statusCode >= 500,
        );
      }
      if (response.contentLength != null &&
          response.contentLength! > maxResponseBytes) {
        return const _JsonResponse(hadFatalError: true);
      }
      final bytes = await _readWithCap(response.stream, maxResponseBytes)
          .timeout(requestTimeout);
      if (bytes == null) {
        return const _JsonResponse(hadFatalError: true);
      }
      final decoded = jsonDecode(utf8.decode(bytes));
      return _JsonResponse(statusCode: 200, decoded: decoded);
    } catch (_) {
      return const _JsonResponse(hadFatalError: true);
    }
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

  void _putInCache(String key, LyricsResult? result) {
    _cache.remove(key);
    while (_cache.length >= maxCacheEntries) {
      _cache.remove(_cache.keys.first);
    }
    _cache[key] = _LyricsCacheEntry(result);
  }

  /// Clears all cached lyrics entries.
  void clearCache() => _cache.clear();

  /// Closes the underlying HTTP client if created by this service.
  void dispose() {
    if (_ownsClient) {
      _client.close();
    }
  }
}

class _JsonResponse {
  final int? statusCode;
  final dynamic decoded;
  final bool hadFatalError;

  const _JsonResponse({
    this.statusCode,
    this.decoded,
    this.hadFatalError = false,
  });
}
