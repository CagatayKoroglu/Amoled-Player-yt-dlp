import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:youtube_explode_dart/youtube_explode_dart.dart';

/// Metadata for a resolved upstream audio stream served by [LocalStreamProxy].
class ProxyStreamSource {
  final Uri url;
  final int totalBytes;
  final String mimeType;
  final String? userAgent;

  const ProxyStreamSource({
    required this.url,
    required this.totalBytes,
    required this.mimeType,
    this.userAgent,
  });

  static final RegExp _safeMimeRegex =
      RegExp(r'^(audio|video)/[a-zA-Z0-9][a-zA-Z0-9.+-]{0,63}$');

  /// Returns [mimeType] without codec parameters (e.g. `audio/mp4`).
  String get cleanMimeType {
    final base = mimeType.split(';').first.trim().toLowerCase();
    return _safeMimeRegex.hasMatch(base) ? base : 'audio/mp4';
  }

  /// Returns the User-Agent bound to this stream, falling back to client query param.
  String get effectiveUserAgent =>
      (userAgent != null && userAgent!.isNotEmpty)
          ? userAgent!
          : LocalStreamProxy.userAgentForUri(url);

  /// Whether this stream's client supports full unbounded playback without
  /// mid-stream 403 cutoffs (e.g. `VISIONOS`, `ANDROID_VR`).
  bool get supportsUnboundedPlayback {
    final client = url.queryParameters['c']?.toUpperCase();
    return client == 'VISIONOS' || client == 'ANDROID_VR';
  }
}

/// Callback used by [LocalStreamProxy] to resolve (or refresh) a stream source.
typedef StreamSourceResolver = Future<ProxyStreamSource> Function(
  String videoId, {
  required bool lowDataMode,
  bool forceRefresh,
});

/// Local loopback HTTP proxy that translates ExoPlayer byte-range requests
/// into bounded 512 KB upstream requests with the appropriate YouTube User-Agent.
class LocalStreamProxy {
  static const int chunkSizeBytes = 512 * 1024;
  static const int _maxRedirects = 3;
  static const String androidUserAgent =
      'com.google.android.youtube/20.10.38 (Linux; U; Android 11) gzip';
  static const String webUserAgent =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36';
  static const String iosUserAgent =
      'com.google.ios.youtube/21.03.1 (iPhone16,2; U; CPU iOS 18_2 like Mac OS X;)';
  static const String visionOsUserAgent =
      'Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 '
      '(KHTML, like Gecko) Version/26.0 Safari/605.1.15';
  static const String visionOs01UserAgent =
      'Mozilla/5.0 (Macintosh; Intel Mac OS X 14_6) AppleWebKit/605.1.15 '
      '(KHTML, like Gecko) Version/17.5 Safari/605.1.15';
  static const String androidVr65UserAgent =
      'com.google.android.apps.youtube.vr.oculus/1.65.10 (Linux; U; Android 12L; '
      'eureka-user Build/SQ3A.220605.009.A1) gzip';
  static const String androidVrUserAgent =
      'com.google.android.apps.youtube.vr.oculus/1.43.32 (Linux; U; Android 12; '
      'en_US; Quest 3; Build/SQ3A.220605.009.A1; Cronet/107.0.5284.2)';
  static const String androidVr61UserAgent =
      'com.google.android.apps.youtube.vr.oculus/1.61.48 (Linux; U; Android 12; '
      'en_US; Quest 3; Build/SQ3A.220605.009.A1; Cronet/132.0.6808.3)';

  static const Set<String> _rangeHeaderClients = <String>{
    'ANDROID',
    'ANDROID_MUSIC',
    'ANDROID_VR',
    'IOS',
    'IOS_MUSIC',
    'VISIONOS',
  };

  final StreamSourceResolver _resolveSource;
  final bool _allowInsecureLoopbackUpstream;
  final String _sessionToken = _generateSessionToken();
  final HttpClient _httpClient = HttpClient()
    ..connectionTimeout = const Duration(seconds: 15);

  HttpServer? _server;
  Future<HttpServer>? _starting;
  bool _closed = false;

  LocalStreamProxy(
    this._resolveSource, {
    @visibleForTesting bool allowInsecureLoopbackUpstream = false,
  }) : _allowInsecureLoopbackUpstream = allowInsecureLoopbackUpstream;

  static String _generateSessionToken() {
    final rng = Random.secure();
    final bytes = List<int>.generate(32, (_) => rng.nextInt(256));
    return base64UrlEncode(bytes).replaceAll('=', '');
  }

  static bool _constantTimeEquals(String a, String b) {
    final aBytes = utf8.encode(a);
    final bBytes = utf8.encode(b);
    if (aBytes.length != bBytes.length) return false;
    var diff = 0;
    for (var i = 0; i < aBytes.length; i++) {
      diff |= aBytes[i] ^ bBytes[i];
    }
    return diff == 0;
  }

  /// Validates that an upstream audio stream URI uses HTTPS, carries no
  /// `userInfo`, is not a private/loopback/IP-literal host, and targets
  /// `googlevideo.com` or `youtube.com`.
  static bool isAllowedUpstreamUrl(Uri uri) {
    if (uri.scheme.toLowerCase() != 'https') return false;
    if (uri.host.isEmpty || uri.userInfo.isNotEmpty) return false;
    final host = uri.host.toLowerCase().replaceAll(RegExp(r'\.+$'), '');
    if (host.isEmpty || host == 'localhost' || host.endsWith('.local')) {
      return false;
    }
    final bareHost = (host.startsWith('[') && host.endsWith(']'))
        ? host.substring(1, host.length - 1)
        : host;
    if (InternetAddress.tryParse(bareHost) != null) return false;
    return host == 'googlevideo.com' ||
        host.endsWith('.googlevideo.com') ||
        host == 'youtube.com' ||
        host.endsWith('.youtube.com');
  }

  bool _isAllowedForProxy(Uri uri) {
    if (isAllowedUpstreamUrl(uri)) return true;
    if (_allowInsecureLoopbackUpstream &&
        uri.scheme.toLowerCase() == 'http' &&
        uri.userInfo.isEmpty &&
        (uri.host == '127.0.0.1' || uri.host == 'localhost')) {
      return true;
    }
    return false;
  }

  bool _isAllowedHostHeader(String? hostHeader, int port) {
    if (hostHeader == null) return false;
    final normalized = hostHeader.trim().toLowerCase();
    return normalized == '127.0.0.1:$port' || normalized == 'localhost:$port';
  }

  /// Returns the User-Agent header matching [uri]'s YouTube client type.
  static String userAgentForUri(Uri uri) {
    final client = uri.queryParameters['c']?.toUpperCase();
    switch (client) {
      case 'VISIONOS':
        return visionOsUserAgent;
      case 'ANDROID_VR':
        return androidVr65UserAgent;
      case 'ANDROID':
      case 'ANDROID_MUSIC':
        return androidUserAgent;
      case 'IOS':
      case 'IOS_MUSIC':
        return iosUserAgent;
      default:
        return webUserAgent;
    }
  }

  /// Whether [uri]'s YouTube client expects HTTP `Range` headers instead of `&range=`.
  static bool usesRangeHeader(Uri uri) {
    final client = uri.queryParameters['c']?.toUpperCase();
    return client != null && _rangeHeaderClients.contains(client);
  }

  /// Returns HTTP headers for direct playback of [uri].
  static Map<String, String> headersForUri(Uri uri) {
    return <String, String>{
      HttpHeaders.userAgentHeader: userAgentForUri(uri),
    };
  }

  /// Ensures the loopback HTTP server is bound and returns its port.
  Future<int> ensureStarted() async {
    if (_closed) {
      throw StateError('LocalStreamProxy has been closed');
    }
    if (_server != null) {
      return _server!.port;
    }
    final pending = _starting ??= _bindServer();
    final server = await pending;
    return server.port;
  }

  Future<HttpServer> _bindServer() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    if (_closed) {
      await server.close(force: true);
      throw StateError('LocalStreamProxy closed during startup');
    }
    _server = server;
    server.listen(
      (request) {
        unawaited(_handleRequest(request));
      },
      onError: (Object _, StackTrace __) {},
    );
    return server;
  }

  /// Builds the local proxy URL for [videoId].
  Future<Uri> uriFor(String videoId, {bool lowDataMode = false}) async {
    if (!StreamService.isValidVideoId(videoId)) {
      throw ArgumentError('Invalid videoId format');
    }
    final port = await ensureStarted();
    return Uri(
      scheme: 'http',
      host: InternetAddress.loopbackIPv4.address,
      port: port,
      path: '/stream',
      queryParameters: <String, String>{
        'id': videoId,
        'low': lowDataMode ? '1' : '0',
        't': _sessionToken,
      },
    );
  }

  Future<void> _handleRequest(HttpRequest request) async {
    final response = request.response;
    response.headers.set('X-Content-Type-Options', 'nosniff');
    try {
      final serverPort = _server?.port;
      if (serverPort == null ||
          !_isAllowedHostHeader(
            request.headers.value(HttpHeaders.hostHeader),
            serverPort,
          )) {
        response.statusCode = HttpStatus.forbidden;
        await response.close();
        return;
      }

      if (request.method != 'GET' && request.method != 'HEAD') {
        response.statusCode = HttpStatus.methodNotAllowed;
        await response.close();
        return;
      }

      if (request.uri.path != '/stream') {
        response.statusCode = HttpStatus.notFound;
        await response.close();
        return;
      }

      final token = request.uri.queryParameters['t'] ?? '';
      if (token.isEmpty || !_constantTimeEquals(token, _sessionToken)) {
        response.statusCode = HttpStatus.forbidden;
        await response.close();
        return;
      }

      final videoId = request.uri.queryParameters['id'];
      if (!StreamService.isValidVideoId(videoId)) {
        response.statusCode = HttpStatus.badRequest;
        await response.close();
        return;
      }
      final validVideoId = videoId!;

      final lowDataMode = request.uri.queryParameters['low'] == '1';
      var source = await _resolveSource(
        validVideoId,
        lowDataMode: lowDataMode,
        forceRefresh: false,
      );

      var totalBytes = source.totalBytes;
      final rangeHeader = request.headers.value(HttpHeaders.rangeHeader);
      var parsedRange = _parseRange(rangeHeader, totalBytes);
      if (rangeHeader != null && parsedRange == null) {
        response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes */$totalBytes',
        );
        await response.close();
        return;
      }

      var start = parsedRange?.start ?? 0;
      var end = parsedRange?.end ?? (totalBytes > 0 ? totalBytes - 1 : 0);
      var contentLength = totalBytes > 0 ? (end - start + 1) : 0;

      if (request.method == 'HEAD' || contentLength == 0) {
        response.statusCode =
            parsedRange != null ? HttpStatus.partialContent : HttpStatus.ok;
        response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
        response.headers.set(HttpHeaders.contentTypeHeader, source.cleanMimeType);
        response.contentLength = contentLength;
        if (parsedRange != null) {
          response.headers.set(
            HttpHeaders.contentRangeHeader,
            'bytes $start-$end/$totalBytes',
          );
        }
        await response.close();
        return;
      }

      // Fetch and verify the first upstream chunk BEFORE committing 200/206 headers
      // so a 403/5xx never produces a truncated 0-byte 206 response for ExoPlayer.
      var firstChunkEnd = min(start + chunkSizeBytes - 1, end);
      var firstChunk = await _fetchChunk(source, start, firstChunkEnd);
      var refreshed = false;

      if (firstChunk.statusCode != HttpStatus.ok &&
          firstChunk.statusCode != HttpStatus.partialContent) {
        refreshed = true;
        await firstChunk.drainQuietly();
        source = await _resolveSource(
          validVideoId,
          lowDataMode: lowDataMode,
          forceRefresh: true,
        );
        totalBytes = source.totalBytes;
        parsedRange = _parseRange(rangeHeader, totalBytes);
        if (rangeHeader != null && parsedRange == null) {
          response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
          response.headers.set(
            HttpHeaders.contentRangeHeader,
            'bytes */$totalBytes',
          );
          await response.close();
          return;
        }
        start = parsedRange?.start ?? 0;
        end = parsedRange?.end ?? (totalBytes > 0 ? totalBytes - 1 : 0);
        contentLength = totalBytes > 0 ? (end - start + 1) : 0;
        if (contentLength == 0) {
          response.statusCode = HttpStatus.badGateway;
          await response.close();
          return;
        }
        firstChunkEnd = min(start + chunkSizeBytes - 1, end);
        firstChunk = await _fetchChunk(source, start, firstChunkEnd);
      }

      if (firstChunk.statusCode != HttpStatus.ok &&
          firstChunk.statusCode != HttpStatus.partialContent) {
        await firstChunk.drainQuietly();
        response.statusCode = HttpStatus.badGateway;
        await response.close();
        return;
      }

      response.statusCode =
          parsedRange != null ? HttpStatus.partialContent : HttpStatus.ok;
      response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      response.headers.set(HttpHeaders.contentTypeHeader, source.cleanMimeType);
      response.contentLength = contentLength;
      if (parsedRange != null) {
        response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $start-$end/$totalBytes',
        );
      }

      final firstOk = await _pipeChunk(
        firstChunk.response,
        response,
        maxBytes: firstChunkEnd - start + 1,
      );
      if (!firstOk) {
        return;
      }

      var offset = firstChunkEnd + 1;
      while (offset <= end && !_closed) {
        final chunkEnd = min(offset + chunkSizeBytes - 1, end);
        final chunkResult = await _fetchChunk(source, offset, chunkEnd);

        if (chunkResult.statusCode == HttpStatus.forbidden && !refreshed) {
          refreshed = true;
          await chunkResult.drainQuietly();
          source = await _resolveSource(
            validVideoId,
            lowDataMode: lowDataMode,
            forceRefresh: true,
          );
          continue;
        }

        if (chunkResult.statusCode != HttpStatus.ok &&
            chunkResult.statusCode != HttpStatus.partialContent) {
          await chunkResult.drainQuietly();
          break;
        }

        final streamedOk = await _pipeChunk(
          chunkResult.response,
          response,
          maxBytes: chunkEnd - offset + 1,
        );
        if (!streamedOk) {
          break;
        }
        offset = chunkEnd + 1;
      }
    } catch (_) {
      try {
        response.statusCode = HttpStatus.badGateway;
      } catch (_) {}
    } finally {
      try {
        await response.close();
      } catch (_) {}
    }
  }

  Future<_UpstreamChunk> _fetchChunk(
    ProxyStreamSource source,
    int start,
    int end,
  ) async {
    final url = source.url;
    if (!_isAllowedForProxy(url)) {
      throw StateError('Upstream stream URL rejected by security policy');
    }

    final useRangeHdr = usesRangeHeader(url);
    var currentUri = useRangeHdr
        ? url
        : url.replace(
            queryParameters: Map<String, String>.from(url.queryParameters)
              ..['range'] = '$start-$end',
          );

    for (var redirects = 0; redirects <= _maxRedirects; redirects++) {
      if (!_isAllowedForProxy(currentUri)) {
        throw StateError('Upstream redirect URL rejected by security policy');
      }
      final req = await _httpClient.getUrl(currentUri);
      req.followRedirects = false;
      req.headers.set(HttpHeaders.userAgentHeader, source.effectiveUserAgent);
      if (useRangeHdr) {
        req.headers.set(HttpHeaders.rangeHeader, 'bytes=$start-$end');
      }
      final resp = await req.close();
      final status = resp.statusCode;
      if (status == HttpStatus.movedPermanently ||
          status == HttpStatus.found ||
          status == HttpStatus.seeOther ||
          status == HttpStatus.temporaryRedirect ||
          status == HttpStatus.permanentRedirect) {
        final location = resp.headers.value(HttpHeaders.locationHeader);
        await resp.drain<void>();
        if (location == null || location.isEmpty || redirects == _maxRedirects) {
          throw StateError('Invalid or excessive upstream redirects');
        }
        currentUri = currentUri.resolve(location);
        continue;
      }
      return _UpstreamChunk(resp);
    }
    throw StateError('Upstream redirect limit exceeded');
  }

  Future<bool> _pipeChunk(
    HttpClientResponse upstream,
    HttpResponse downstream, {
    required int maxBytes,
  }) async {
    var remaining = maxBytes;
    try {
      await for (final data in upstream) {
        if (_closed || remaining <= 0) {
          break;
        }
        if (data.length <= remaining) {
          downstream.add(data);
          remaining -= data.length;
        } else {
          downstream.add(data.sublist(0, remaining));
          remaining = 0;
          break;
        }
      }
      await downstream.flush();
      return true;
    } on SocketException {
      return false;
    } on HttpException {
      return false;
    }
  }

  static _ByteRange? _parseRange(String? header, int totalBytes) {
    if (header == null || totalBytes <= 0) return null;
    final trimmed = header.trim();
    if (!trimmed.startsWith('bytes=')) return null;
    final spec = trimmed.substring('bytes='.length).split(',').first.trim();
    final dashIndex = spec.indexOf('-');
    if (dashIndex < 0) return null;

    final startPart = spec.substring(0, dashIndex).trim();
    final endPart = spec.substring(dashIndex + 1).trim();

    if (startPart.isEmpty) {
      if (endPart.isEmpty) return null;
      final suffix = int.tryParse(endPart);
      if (suffix == null || suffix <= 0) return null;
      final start = max(0, totalBytes - suffix);
      return _ByteRange(start, totalBytes - 1);
    }

    final start = int.tryParse(startPart);
    if (start == null || start < 0 || start >= totalBytes) {
      return null;
    }

    if (endPart.isEmpty) {
      return _ByteRange(start, totalBytes - 1);
    }

    final parsedEnd = int.tryParse(endPart);
    if (parsedEnd == null || parsedEnd < start) {
      return null;
    }
    return _ByteRange(start, min(parsedEnd, totalBytes - 1));
  }

  Future<void> close() async {
    _closed = true;
    final server = _server;
    _server = null;
    if (server != null) {
      await server.close(force: true);
    }
    _httpClient.close(force: true);
  }
}

class _ByteRange {
  final int start;
  final int end;

  const _ByteRange(this.start, this.end);
}

class _UpstreamChunk {
  final HttpClientResponse response;

  _UpstreamChunk(this.response);

  int get statusCode => response.statusCode;

  Future<void> drainQuietly() async {
    try {
      await response.drain<void>();
    } catch (_) {}
  }
}

class _InnerTubeClientProfile {
  final String clientId;
  final String clientName;
  final String clientVersion;
  final String endpoint;
  final String origin;
  final String userAgent;
  final Map<String, Object> extraContext;

  const _InnerTubeClientProfile({
    required this.clientId,
    required this.clientName,
    required this.clientVersion,
    required this.endpoint,
    required this.origin,
    required this.userAgent,
    required this.extraContext,
  });
}

/// Direct InnerTube `/youtubei/v1/player` extractor modeled on MetrolistGroup/innertubex.
/// Fetches guest `visitorData` from `sw.js_data`, queries non-PoToken full-track clients
/// (`VISIONOS`, `ANDROID_VR`, last-resort `IOS`), and verifies 2-offset stream reachability.
class InnerTubePlayerExtractor {
  static const Duration _visitorTtl = Duration(minutes: 30);
  static final RegExp _visitorDataRegex =
      RegExp(r'^[A-Za-z0-9_\-%+=.]{8,512}$');
  static final RegExp _audioMimeRegex =
      RegExp(r'^audio/[a-zA-Z0-9][a-zA-Z0-9.+-]{0,63}$');
  static final RegExp _mediaMimeRegex =
      RegExp(r'^(audio|video)/[a-zA-Z0-9][a-zA-Z0-9.+-]{0,63}$');

  static const List<_InnerTubeClientProfile> _clients = <_InnerTubeClientProfile>[
    _InnerTubeClientProfile(
      clientId: '101',
      clientName: 'VISIONOS',
      clientVersion: '1.02',
      endpoint: 'https://music.youtube.com/youtubei/v1/player?prettyPrint=false',
      origin: 'https://music.youtube.com',
      userAgent: LocalStreamProxy.visionOsUserAgent,
      extraContext: <String, Object>{
        'osName': 'visionOS',
        'osVersion': '26.5.23O471',
        'deviceMake': 'Apple',
        'deviceModel': 'RealityDevice17,1',
      },
    ),
    _InnerTubeClientProfile(
      clientId: '101',
      clientName: 'VISIONOS',
      clientVersion: '0.1',
      endpoint: 'https://music.youtube.com/youtubei/v1/player?prettyPrint=false',
      origin: 'https://music.youtube.com',
      userAgent: LocalStreamProxy.visionOs01UserAgent,
      extraContext: <String, Object>{
        'osName': 'VISION_OS',
        'osVersion': '1.3',
        'deviceMake': 'Apple',
        'deviceModel': 'RealityDevice14,1',
        'platform': 'MOBILE',
      },
    ),
    _InnerTubeClientProfile(
      clientId: '28',
      clientName: 'ANDROID_VR',
      clientVersion: '1.65.10',
      endpoint: 'https://music.youtube.com/youtubei/v1/player?prettyPrint=false',
      origin: 'https://music.youtube.com',
      userAgent: LocalStreamProxy.androidVr65UserAgent,
      extraContext: <String, Object>{
        'osName': 'Android',
        'osVersion': '12L',
        'deviceMake': 'Oculus',
        'deviceModel': 'Quest 3',
        'androidSdkVersion': 32,
        'userAgent': LocalStreamProxy.androidVr65UserAgent,
      },
    ),
    _InnerTubeClientProfile(
      clientId: '28',
      clientName: 'ANDROID_VR',
      clientVersion: '1.43.32',
      endpoint: 'https://www.youtube.com/youtubei/v1/player?prettyPrint=false',
      origin: 'https://www.youtube.com',
      userAgent: LocalStreamProxy.androidVrUserAgent,
      extraContext: <String, Object>{
        'osName': 'Android',
        'osVersion': '12',
        'deviceMake': 'Oculus',
        'deviceModel': 'Quest 3',
        'androidSdkVersion': 32,
      },
    ),
    _InnerTubeClientProfile(
      clientId: '28',
      clientName: 'ANDROID_VR',
      clientVersion: '1.61.48',
      endpoint: 'https://www.youtube.com/youtubei/v1/player?prettyPrint=false',
      origin: 'https://www.youtube.com',
      userAgent: LocalStreamProxy.androidVr61UserAgent,
      extraContext: <String, Object>{
        'osName': 'Android',
        'osVersion': '12',
        'deviceMake': 'Oculus',
        'deviceModel': 'Quest 3',
        'androidSdkVersion': 32,
      },
    ),
    _InnerTubeClientProfile(
      clientId: '5',
      clientName: 'IOS',
      clientVersion: '21.03.1',
      endpoint: 'https://music.youtube.com/youtubei/v1/player?prettyPrint=false',
      origin: 'https://music.youtube.com',
      userAgent: LocalStreamProxy.iosUserAgent,
      extraContext: <String, Object>{
        'osName': 'iOS',
        'osVersion': '18.2.22C152',
        'deviceMake': 'Apple',
        'deviceModel': 'iPhone16,2',
      },
    ),
  ];

  final http.Client _httpClient;
  final bool _ownsClient;

  String? _visitorData;
  DateTime? _visitorDataFetchedAt;

  InnerTubePlayerExtractor({http.Client? httpClient})
      : _httpClient = httpClient ?? http.Client(),
        _ownsClient = httpClient == null;

  void invalidateVisitorData() {
    _visitorData = null;
    _visitorDataFetchedAt = null;
  }

  Future<String> fetchVisitorData({bool forceRefresh = false}) async {
    final cached = _visitorData;
    final fetchedAt = _visitorDataFetchedAt;
    if (!forceRefresh &&
        cached != null &&
        cached.isNotEmpty &&
        fetchedAt != null &&
        DateTime.now().difference(fetchedAt) < _visitorTtl) {
      return cached;
    }

    for (final urlStr in const <String>[
      'https://music.youtube.com/sw.js_data',
      'https://www.youtube.com/sw.js_data',
    ]) {
      try {
        final resp = await _httpClient.get(
          Uri.parse(urlStr),
          headers: const <String, String>{
            HttpHeaders.userAgentHeader: LocalStreamProxy.webUserAgent,
          },
        ).timeout(const Duration(seconds: 8));
        if (resp.statusCode != HttpStatus.ok) continue;

        final parsed = _extractVisitorDataFromBody(resp.body);
        if (parsed != null && parsed.isNotEmpty) {
          _visitorData = parsed;
          _visitorDataFetchedAt = DateTime.now();
          return parsed;
        }
      } catch (_) {}
    }
    return '';
  }

  static String? _extractVisitorDataFromBody(String body) {
    var raw = body;
    if (raw.startsWith(")]}'")) {
      final newlineIdx = raw.indexOf('\n');
      raw = newlineIdx >= 0 ? raw.substring(newlineIdx + 1) : raw.substring(4);
    }

    try {
      final decoded = jsonDecode(raw);
      final target = (decoded is List &&
              decoded.isNotEmpty &&
              decoded[0] is List &&
              (decoded[0] as List).length > 2)
          ? (decoded[0] as List)[2]
          : decoded;
      final found = _findVisitorString(target);
      if (found != null && _visitorDataRegex.hasMatch(found)) {
        return found;
      }
    } catch (_) {}

    final match = RegExp(r'(Cg[ts][A-Za-z0-9_\-%+=.]{5,509})').firstMatch(raw);
    final candidate = match?.group(1);
    return (candidate != null && _visitorDataRegex.hasMatch(candidate))
        ? candidate
        : null;
  }

  static String? _findVisitorString(dynamic node) {
    if (node is String) {
      if (node.startsWith('Cgt') || node.startsWith('Cgs')) {
        return node;
      }
      return null;
    }
    if (node is List) {
      for (final item in node) {
        final hit = _findVisitorString(item);
        if (hit != null) return hit;
      }
    }
    return null;
  }

  Future<List<ProxyStreamSource>> extractStreams(
    String videoId, {
    required bool lowDataMode,
    bool forceRefreshVisitor = false,
  }) async {
    if (!StreamService.isValidVideoId(videoId)) {
      throw ArgumentError('Invalid videoId format');
    }
    var visitorData = '';
    try {
      visitorData = await fetchVisitorData(forceRefresh: forceRefreshVisitor);
    } catch (_) {}
    if (!_visitorDataRegex.hasMatch(visitorData)) {
      visitorData = '';
    }

    var resolved = await _tryClients(
      videoId,
      lowDataMode: lowDataMode,
      visitorData: visitorData,
    );

    if (resolved.isEmpty && !forceRefreshVisitor && visitorData.isNotEmpty) {
      try {
        final freshVd = await fetchVisitorData(forceRefresh: true);
        if (freshVd.isNotEmpty && freshVd != visitorData) {
          resolved = await _tryClients(
            videoId,
            lowDataMode: lowDataMode,
            visitorData: freshVd,
          );
        }
      } catch (_) {}
    }

    return resolved;
  }

  Future<List<ProxyStreamSource>> _tryClients(
    String videoId, {
    required bool lowDataMode,
    required String visitorData,
  }) async {
    for (final client in _clients) {
      try {
        final clientCtx = <String, Object>{
          'clientName': client.clientName,
          'clientVersion': client.clientVersion,
          'hl': 'en',
          'gl': 'US',
          ...client.extraContext,
          if (visitorData.isNotEmpty) 'visitorData': visitorData,
        };
        final body = jsonEncode(<String, Object>{
          'context': <String, Object>{'client': clientCtx},
          'videoId': videoId,
          'contentCheckOk': true,
          'racyCheckOk': true,
        });
        final headers = <String, String>{
          HttpHeaders.contentTypeHeader: 'application/json',
          'X-Goog-Api-Format-Version': '1',
          'X-YouTube-Client-Name': client.clientId,
          'X-YouTube-Client-Version': client.clientVersion,
          'X-Origin': client.origin,
          HttpHeaders.refererHeader: '${client.origin}/',
          HttpHeaders.userAgentHeader: client.userAgent,
          if (visitorData.isNotEmpty) 'X-Goog-Visitor-Id': visitorData,
        };

        final resp = await _httpClient
            .post(Uri.parse(client.endpoint), headers: headers, body: body)
            .timeout(const Duration(seconds: 10));
        if (resp.statusCode != HttpStatus.ok) continue;

        final decoded = jsonDecode(resp.body);
        if (decoded is! Map<String, dynamic>) continue;
        final playability = decoded['playabilityStatus'];
        if (playability is! Map || playability['status'] != 'OK') continue;

        final streamingData = decoded['streamingData'];
        if (streamingData is! Map) continue;

        final candidates = _parseAudioFormats(
          streamingData,
          userAgent: client.userAgent,
          lowDataMode: lowDataMode,
        );
        if (candidates.isEmpty) continue;

        for (var i = 0; i < candidates.length; i++) {
          final candidate = candidates[i];
          if (await _probeStream(candidate)) {
            if (i == 0) return candidates;
            return <ProxyStreamSource>[
              candidate,
              ...candidates.sublist(0, i),
              ...candidates.sublist(i + 1),
            ];
          }
        }
      } catch (_) {}
    }
    return const <ProxyStreamSource>[];
  }

  List<ProxyStreamSource> _parseAudioFormats(
    Map<dynamic, dynamic> streamingData, {
    required String userAgent,
    required bool lowDataMode,
  }) {
    final adaptive = streamingData['adaptiveFormats'];
    final rawFormats = <Map<dynamic, dynamic>>[];

    if (adaptive is List) {
      for (final item in adaptive) {
        if (item is Map &&
            item['mimeType'] is String &&
            item['url'] is String &&
            (item['url'] as String).isNotEmpty) {
          final baseMime = (item['mimeType'] as String)
              .split(';')
              .first
              .trim()
              .toLowerCase();
          if (!_audioMimeRegex.hasMatch(baseMime)) continue;
          final parsedUri = Uri.tryParse(item['url'] as String);
          if (parsedUri == null ||
              !LocalStreamProxy.isAllowedUpstreamUrl(parsedUri)) {
            continue;
          }
          final clen = int.tryParse(item['contentLength']?.toString() ?? '') ?? 0;
          if (clen > 0) {
            rawFormats.add(item);
          }
        }
      }
    }

    if (rawFormats.isEmpty && streamingData['formats'] is List) {
      for (final item in streamingData['formats'] as List) {
        if (item is Map &&
            item['url'] is String &&
            (item['url'] as String).isNotEmpty) {
          final baseMime = (item['mimeType'] as String? ?? 'audio/mp4')
              .split(';')
              .first
              .trim()
              .toLowerCase();
          if (!_mediaMimeRegex.hasMatch(baseMime)) continue;
          final parsedUri = Uri.tryParse(item['url'] as String);
          if (parsedUri == null ||
              !LocalStreamProxy.isAllowedUpstreamUrl(parsedUri)) {
            continue;
          }
          final clen = int.tryParse(item['contentLength']?.toString() ?? '') ?? 0;
          if (clen > 0) {
            rawFormats.add(item);
          }
        }
      }
    }

    if (rawFormats.isEmpty) return const <ProxyStreamSource>[];

    final mp4 = <Map<dynamic, dynamic>>[];
    final other = <Map<dynamic, dynamic>>[];
    for (final f in rawFormats) {
      final mime = (f['mimeType'] as String? ?? '').toLowerCase();
      if (mime.contains('mp4')) {
        mp4.add(f);
      } else {
        other.add(f);
      }
    }

    int compareBitrate(Map<dynamic, dynamic> a, Map<dynamic, dynamic> b) {
      final ba = (a['bitrate'] as num?)?.toInt() ?? 0;
      final bb = (b['bitrate'] as num?)?.toInt() ?? 0;
      return lowDataMode ? ba.compareTo(bb) : bb.compareTo(ba);
    }

    mp4.sort(compareBitrate);
    other.sort(compareBitrate);

    final ordered = <Map<dynamic, dynamic>>[...mp4, ...other];
    return ordered.map((f) {
      final rawMime = (f['mimeType'] as String? ?? 'audio/mp4');
      final baseMime = rawMime.split(';').first.trim().toLowerCase();
      final safeMime =
          _mediaMimeRegex.hasMatch(baseMime) ? baseMime : 'audio/mp4';
      final clen = int.parse(f['contentLength'].toString());
      return ProxyStreamSource(
        url: Uri.parse(f['url'] as String),
        totalBytes: clen,
        mimeType: safeMime,
        userAgent: userAgent,
      );
    }).toList();
  }

  static const int _secondProbeOffset = 524288;

  Future<bool> _probeRange(ProxyStreamSource source, int start, int end) async {
    if (!LocalStreamProxy.isAllowedUpstreamUrl(source.url)) {
      return false;
    }
    try {
      final req = http.Request('GET', source.url)
        ..headers[HttpHeaders.userAgentHeader] = source.effectiveUserAgent
        ..headers[HttpHeaders.rangeHeader] = 'bytes=$start-$end';
      final streamed = await _httpClient
          .send(req)
          .timeout(const Duration(seconds: 6));
      try {
        await streamed.stream.drain<void>();
      } catch (_) {}
      return streamed.statusCode == HttpStatus.ok ||
          streamed.statusCode == HttpStatus.partialContent;
    } catch (_) {
      return false;
    }
  }

  /// Performs a 2-offset reachability probe (`bytes=0-15`, and when the stream
  /// exceeds 512 KB also `bytes=524288-524303`) to immediately reject clients
  /// like `IOS` that pass byte 0-15 and then return 403 past 256 KB.
  Future<bool> _probeStream(ProxyStreamSource source) async {
    if (!await _probeRange(source, 0, 15)) {
      return false;
    }
    if (source.totalBytes > _secondProbeOffset) {
      final secondEnd = min(_secondProbeOffset + 15, source.totalBytes - 1);
      if (!await _probeRange(source, _secondProbeOffset, secondEnd)) {
        return false;
      }
    }
    return true;
  }

  void dispose() {
    if (_ownsClient) {
      _httpClient.close();
    }
  }
}

/// Resolves direct, ad-free audio-only stream URLs from YouTube video IDs.
class StreamService {
  final YoutubeExplode _yt = YoutubeExplode(httpClient: _StreamCheckHttpClient());
  final InnerTubePlayerExtractor _innerTube;
  final Map<String, _CachedStream> _cache = {};
  late final LocalStreamProxy _proxy = LocalStreamProxy(_resolveProxySource);

  static final RegExp videoIdRegex = RegExp(r'^[A-Za-z0-9_-]{6,32}$');
  static const int maxCacheEntries = 50;
  static const Duration _cacheTtl = Duration(minutes: 20);

  static bool isValidVideoId(String? videoId) =>
      videoId != null && videoIdRegex.hasMatch(videoId);

  @visibleForTesting
  int get debugCacheSize => _cache.length;

  StreamService({InnerTubePlayerExtractor? innerTube})
      : _innerTube = innerTube ?? InnerTubePlayerExtractor();

  /// Returns HTTP headers matching [uri]'s YouTube client type.
  static Map<String, String> headersForStreamUri(Uri uri) =>
      LocalStreamProxy.headersForUri(uri);

  /// Invalidates cached streams and guest visitorData for [videoId].
  void invalidateVideo(String videoId) {
    _cache.remove(videoId);
    _innerTube.invalidateVisitorData();
  }

  /// Returns a local loopback proxy URI for [videoId] suitable for ExoPlayer.
  Future<Uri> getProxyStreamUri(
    String videoId, {
    bool lowDataMode = false,
  }) async {
    // Prime the stream cache before handing the proxy URI to ExoPlayer so
    // manifest errors surface immediately for fallback handling.
    await _getOrFetchSources(videoId, lowDataMode: lowDataMode);
    return _proxy.uriFor(videoId, lowDataMode: lowDataMode);
  }

  Future<ProxyStreamSource> _resolveProxySource(
    String videoId, {
    required bool lowDataMode,
    bool forceRefresh = false,
  }) async {
    final sources = await _getOrFetchSources(
      videoId,
      lowDataMode: lowDataMode,
      forceRefresh: forceRefresh,
    );
    return sources.first;
  }

  Future<List<ProxyStreamSource>> _getOrFetchSources(
    String videoId, {
    required bool lowDataMode,
    bool forceRefresh = false,
  }) async {
    if (!isValidVideoId(videoId)) {
      throw ArgumentError('Invalid videoId format');
    }
    if (forceRefresh) {
      _cache.remove(videoId);
    } else {
      final cached = _cache[videoId];
      if (cached != null &&
          cached.lowDataMode == lowDataMode &&
          DateTime.now().difference(cached.fetchedAt) < _cacheTtl) {
        // Refresh insertion order for LRU eviction.
        _cache.remove(videoId);
        _cache[videoId] = cached;
        return cached.sources;
      }
    }

    var sources = const <ProxyStreamSource>[];
    try {
      sources = await _innerTube.extractStreams(
        videoId,
        lowDataMode: lowDataMode,
        forceRefreshVisitor: forceRefresh,
      );
    } catch (_) {}

    if (sources.isEmpty) {
      sources = await _extractWithExplode(videoId, lowDataMode: lowDataMode);
    }

    _cache.remove(videoId);
    _cache[videoId] = _CachedStream(
      sources: sources,
      lowDataMode: lowDataMode,
      fetchedAt: DateTime.now(),
    );
    while (_cache.length > maxCacheEntries) {
      _cache.remove(_cache.keys.first);
    }
    return sources;
  }

  Future<List<ProxyStreamSource>> _extractWithExplode(
    String videoId, {
    required bool lowDataMode,
  }) async {
    StreamManifest manifest;
    try {
      manifest = await _yt.videos.streamsClient.getManifest(videoId);
    } catch (_) {
      manifest = await _yt.videos.streamsClient.getManifest(
        videoId,
        ytClients: [
          YoutubeApiClient.tv,
          YoutubeApiClient.ios,
        ],
      );
    }

    final audioStreams = manifest.audioOnly.toList();
    final List<StreamInfo> ordered;
    if (audioStreams.isEmpty) {
      final muxed = manifest.muxed.toList();
      if (muxed.isEmpty) {
        throw StateError('No playable stream available for $videoId');
      }
      muxed.sort(
        (a, b) => a.bitrate.bitsPerSecond.compareTo(b.bitrate.bitsPerSecond),
      );
      ordered = <StreamInfo>[
        lowDataMode ? muxed.first : muxed.last,
      ];
    } else {
      final mp4Streams = audioStreams
          .where((s) => s.codec.mimeType.contains('mp4'))
          .toList()
        ..sort(
          (a, b) => a.bitrate.bitsPerSecond.compareTo(b.bitrate.bitsPerSecond),
        );
      final otherStreams = audioStreams
          .where((s) => !s.codec.mimeType.contains('mp4'))
          .toList()
        ..sort(
          (a, b) => a.bitrate.bitsPerSecond.compareTo(b.bitrate.bitsPerSecond),
        );

      ordered = <StreamInfo>[
        ...(lowDataMode ? mp4Streams : mp4Streams.reversed),
        ...(lowDataMode ? otherStreams : otherStreams.reversed),
      ];
    }

    final results = ordered
        .where((s) => LocalStreamProxy.isAllowedUpstreamUrl(s.url))
        .map(
          (s) => ProxyStreamSource(
            url: s.url,
            totalBytes: s.size.totalBytes,
            mimeType: s.codec.mimeType.split(';').first.trim(),
            userAgent: LocalStreamProxy.userAgentForUri(s.url),
          ),
        )
        .toList();
    if (results.isEmpty) {
      throw StateError('No allowed HTTPS stream available for $videoId');
    }
    return results;
  }

  /// Returns an ordered list of resolved [ProxyStreamSource] candidates for [videoId].
  Future<List<ProxyStreamSource>> resolveAudioSources(
    String videoId, {
    bool lowDataMode = false,
    bool forceRefresh = false,
  }) {
    return _getOrFetchSources(
      videoId,
      lowDataMode: lowDataMode,
      forceRefresh: forceRefresh,
    );
  }

  /// Returns an ordered list of candidate audio stream URLs for [videoId].
  /// Prefers `audio/mp4` (AAC/M4A) for universal Android ExoPlayer hardware
  /// compatibility, falling back to WebM/Opus or muxed streams if needed.
  Future<List<Uri>> resolveAudioCandidates(
    String videoId, {
    bool lowDataMode = false,
  }) async {
    final sources =
        await _getOrFetchSources(videoId, lowDataMode: lowDataMode);
    return sources.map((s) => s.url).toList();
  }

  /// Returns the primary audio-only stream URL for [videoId].
  Future<Uri> resolveAudioUrl(String videoId, {bool lowDataMode = false}) async {
    final candidates =
        await resolveAudioCandidates(videoId, lowDataMode: lowDataMode);
    return candidates.first;
  }

  void clearCache() => _cache.clear();

  void dispose() {
    _cache.clear();
    unawaited(_proxy.close());
    _innerTube.dispose();
    _yt.close();
  }
}

class _CachedStream {
  final List<ProxyStreamSource> sources;
  final bool lowDataMode;
  final DateTime fetchedAt;

  const _CachedStream({
    required this.sources,
    required this.lowDataMode,
    required this.fetchedAt,
  });
}

/// Custom [YoutubeHttpClient] that falls back to a 1-byte ranged GET with the
/// matching client User-Agent when YouTube rejects HEAD probes with 403.
class _StreamCheckHttpClient extends YoutubeHttpClient {
  @override
  Future<http.Response> head(Uri url, {Map<String, String>? headers}) async {
    final resp = await super.head(url, headers: headers);
    if (resp.statusCode != HttpStatus.forbidden ||
        !url.path.contains('videoplayback')) {
      return resp;
    }

    final useRangeHdr = LocalStreamProxy.usesRangeHeader(url);
    final Uri probeUri;
    if (useRangeHdr) {
      probeUri = url;
    } else {
      final qp = Map<String, String>.from(url.queryParameters)
        ..['range'] = '0-0';
      probeUri = url.replace(queryParameters: qp);
    }

    if (!LocalStreamProxy.isAllowedUpstreamUrl(probeUri)) {
      return resp;
    }
    final probeHeaders = <String, String>{
      ...?headers,
      HttpHeaders.userAgentHeader: LocalStreamProxy.userAgentForUri(url),
      if (useRangeHdr) HttpHeaders.rangeHeader: 'bytes=0-0',
    };
    final probeResp = await get(probeUri, headers: probeHeaders);
    final mappedStatus = probeResp.statusCode == HttpStatus.partialContent
        ? HttpStatus.ok
        : probeResp.statusCode;
    return http.Response(
      '',
      mappedStatus,
      headers: probeResp.headers,
      request: resp.request,
    );
  }
}
