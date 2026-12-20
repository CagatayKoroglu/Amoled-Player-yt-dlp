import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:ytm_terminal/services/stream_service.dart';

void main() {
  group('LocalStreamProxy', () {
    late HttpServer upstream;
    late List<int> payload;
    late int upstreamPort;
    String? lastUserAgent;
    String? lastRangeHeader;
    Uri? lastRequestUri;
    bool return403Once = false;
    int refreshCount = 0;

    setUp(() async {
      payload = List<int>.generate(1024, (i) => i % 251);
      lastUserAgent = null;
      lastRangeHeader = null;
      lastRequestUri = null;
      return403Once = false;
      refreshCount = 0;

      upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      upstreamPort = upstream.port;
      upstream.listen((req) async {
        lastUserAgent = req.headers.value(HttpHeaders.userAgentHeader);
        lastRangeHeader = req.headers.value(HttpHeaders.rangeHeader);
        lastRequestUri = req.requestedUri;

        if (return403Once) {
          return403Once = false;
          req.response.statusCode = HttpStatus.forbidden;
          await req.response.close();
          return;
        }

        final rangeSpec =
            req.headers.value(HttpHeaders.rangeHeader)?.replaceFirst('bytes=', '') ??
                req.requestedUri.queryParameters['range'];

        int start = 0;
        int end = payload.length - 1;
        bool isPartial = false;
        if (rangeSpec != null && rangeSpec.contains('-')) {
          final parts = rangeSpec.split('-');
          start = int.parse(parts[0]);
          end = parts[1].isEmpty ? payload.length - 1 : int.parse(parts[1]);
          isPartial = true;
        }

        final slice = payload.sublist(start, min(end + 1, payload.length));
        req.response.statusCode =
            isPartial ? HttpStatus.partialContent : HttpStatus.ok;
        req.response.headers.set(HttpHeaders.contentTypeHeader, 'audio/mp4');
        req.response.contentLength = slice.length;
        req.response.add(slice);
        await req.response.close();
      });
    });

    tearDown(() async {
      await upstream.close(force: true);
    });

    test('serves 206 Partial Content with exact byte range for Android stream',
        () async {
      final proxy = LocalStreamProxy((videoId,
          {required lowDataMode, bool forceRefresh = false}) async {
        return ProxyStreamSource(
          url: Uri.parse('http://127.0.0.1:$upstreamPort/videoplayback?c=ANDROID'),
          totalBytes: payload.length,
          mimeType: 'audio/mp4',
        );
      }, allowInsecureLoopbackUpstream: true);

      final client = HttpClient();
      try {
        final proxyUri = await proxy.uriFor('abc123', lowDataMode: false);
        final req = await client.getUrl(proxyUri);
        req.headers.set(HttpHeaders.rangeHeader, 'bytes=100-249');
        final resp = await req.close();
        final body = await resp.fold<List<int>>(<int>[], (a, b) => a..addAll(b));

        expect(resp.statusCode, HttpStatus.partialContent);
        expect(resp.headers.value(HttpHeaders.acceptRangesHeader), 'bytes');
        expect(resp.headers.value(HttpHeaders.contentTypeHeader), 'audio/mp4');
        expect(resp.contentLength, 150);
        expect(
          resp.headers.value(HttpHeaders.contentRangeHeader),
          'bytes 100-249/${payload.length}',
        );
        expect(body, payload.sublist(100, 250));
        expect(lastUserAgent, LocalStreamProxy.androidUserAgent);
        expect(lastRangeHeader, 'bytes=100-249');
        expect(lastRequestUri?.queryParameters.containsKey('range'), isFalse);
      } finally {
        client.close(force: true);
        await proxy.close();
      }
    });

    test('uses range query param and web User-Agent for non-Android stream',
        () async {
      final proxy = LocalStreamProxy((videoId,
          {required lowDataMode, bool forceRefresh = false}) async {
        return ProxyStreamSource(
          url: Uri.parse('http://127.0.0.1:$upstreamPort/videoplayback?c=WEB'),
          totalBytes: payload.length,
          mimeType: 'audio/webm',
        );
      }, allowInsecureLoopbackUpstream: true);

      final client = HttpClient();
      try {
        final proxyUri = await proxy.uriFor('web123', lowDataMode: true);
        final req = await client.getUrl(proxyUri);
        req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-63');
        final resp = await req.close();
        final body = await resp.fold<List<int>>(<int>[], (a, b) => a..addAll(b));

        expect(resp.statusCode, HttpStatus.partialContent);
        expect(body, payload.sublist(0, 64));
        expect(lastUserAgent, LocalStreamProxy.webUserAgent);
        expect(lastRangeHeader, isNull);
        expect(lastRequestUri?.queryParameters['range'], '0-63');
      } finally {
        client.close(force: true);
        await proxy.close();
      }
    });

    test('supports 200 OK without Range and HEAD requests', () async {
      final proxy = LocalStreamProxy((videoId,
          {required lowDataMode, bool forceRefresh = false}) async {
        return ProxyStreamSource(
          url: Uri.parse('http://127.0.0.1:$upstreamPort/videoplayback?c=ANDROID'),
          totalBytes: payload.length,
          mimeType: 'audio/mp4',
        );
      }, allowInsecureLoopbackUpstream: true);

      final client = HttpClient();
      try {
        final proxyUri = await proxy.uriFor('full123');

        final headReq = await client.openUrl('HEAD', proxyUri);
        headReq.headers.set(HttpHeaders.rangeHeader, 'bytes=0-9');
        final headResp = await headReq.close();
        final headBody =
            await headResp.fold<List<int>>(<int>[], (a, b) => a..addAll(b));
        expect(headResp.statusCode, HttpStatus.partialContent);
        expect(headResp.contentLength, 10);
        expect(headBody, isEmpty);

        final fullReq = await client.getUrl(proxyUri);
        final fullResp = await fullReq.close();
        final fullBody =
            await fullResp.fold<List<int>>(<int>[], (a, b) => a..addAll(b));
        expect(fullResp.statusCode, HttpStatus.ok);
        expect(fullResp.contentLength, payload.length);
        expect(fullBody, payload);
      } finally {
        client.close(force: true);
        await proxy.close();
      }
    });

    test('invalidates cache and retries once on upstream 403', () async {
      return403Once = true;
      final proxy = LocalStreamProxy((videoId,
          {required lowDataMode, bool forceRefresh = false}) async {
        if (forceRefresh) {
          refreshCount++;
        }
        return ProxyStreamSource(
          url: Uri.parse('http://127.0.0.1:$upstreamPort/videoplayback?c=ANDROID'),
          totalBytes: payload.length,
          mimeType: 'audio/mp4',
        );
      }, allowInsecureLoopbackUpstream: true);

      final client = HttpClient();
      try {
        final proxyUri = await proxy.uriFor('retry123');
        final req = await client.getUrl(proxyUri);
        req.headers.set(HttpHeaders.rangeHeader, 'bytes=10-29');
        final resp = await req.close();
        final body = await resp.fold<List<int>>(<int>[], (a, b) => a..addAll(b));

        expect(resp.statusCode, HttpStatus.partialContent);
        expect(refreshCount, 1);
        expect(body, payload.sublist(10, 30));
      } finally {
        client.close(force: true);
        await proxy.close();
      }
    });

    test('streams payloads larger than 512 KB in bounded 512 KB chunks', () async {
      const chunk = LocalStreamProxy.chunkSizeBytes;
      expect(chunk, 512 * 1024);
      const largeSize = (2 * chunk) + 512;
      payload = List<int>.generate(largeSize, (i) => i % 256);
      final observedRanges = <String?>[];

      final largeUpstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      largeUpstream.listen((req) async {
        final rangeSpec =
            req.headers.value(HttpHeaders.rangeHeader)?.replaceFirst('bytes=', '');
        observedRanges.add(rangeSpec);
        final parts = rangeSpec!.split('-');
        final start = int.parse(parts[0]);
        final end = int.parse(parts[1]);
        final slice = payload.sublist(start, end + 1);
        req.response.statusCode = HttpStatus.partialContent;
        req.response.contentLength = slice.length;
        req.response.add(slice);
        await req.response.close();
      });

      final proxy = LocalStreamProxy((videoId,
          {required lowDataMode, bool forceRefresh = false}) async {
        return ProxyStreamSource(
          url: Uri.parse(
            'http://127.0.0.1:${largeUpstream.port}/videoplayback?c=VISIONOS',
          ),
          totalBytes: payload.length,
          mimeType: 'audio/mp4',
        );
      }, allowInsecureLoopbackUpstream: true);

      final client = HttpClient();
      try {
        final proxyUri = await proxy.uriFor('large123');
        final req = await client.getUrl(proxyUri);
        req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-${largeSize - 1}');
        final resp = await req.close();
        final body = await resp.fold<List<int>>(<int>[], (a, b) => a..addAll(b));

        expect(resp.statusCode, HttpStatus.partialContent);
        expect(body.length, largeSize);
        expect(body, payload);
        expect(observedRanges, [
          '0-${chunk - 1}',
          '$chunk-${(2 * chunk) - 1}',
          '${2 * chunk}-${largeSize - 1}',
        ]);
      } finally {
        client.close(force: true);
        await proxy.close();
        await largeUpstream.close(force: true);
      }
    });

    test(
        'forwards IOS User-Agent with Range header and strips codec from Content-Type',
        () async {
      final proxy = LocalStreamProxy((videoId,
          {required lowDataMode, bool forceRefresh = false}) async {
        return ProxyStreamSource(
          url: Uri.parse('http://127.0.0.1:$upstreamPort/videoplayback?c=IOS'),
          totalBytes: payload.length,
          mimeType: 'audio/mp4; codecs="mp4a.40.2"',
          userAgent: LocalStreamProxy.iosUserAgent,
        );
      }, allowInsecureLoopbackUpstream: true);

      final client = HttpClient();
      try {
        final proxyUri = await proxy.uriFor('ios123');
        final req = await client.getUrl(proxyUri);
        req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-63');
        final resp = await req.close();
        final body = await resp.fold<List<int>>(<int>[], (a, b) => a..addAll(b));

        expect(resp.statusCode, HttpStatus.partialContent);
        expect(resp.headers.value(HttpHeaders.contentTypeHeader), 'audio/mp4');
        expect(body, payload.sublist(0, 64));
        expect(lastUserAgent, LocalStreamProxy.iosUserAgent);
        expect(lastRangeHeader, 'bytes=0-63');
        expect(lastRequestUri?.queryParameters.containsKey('range'), isFalse);
      } finally {
        client.close(force: true);
        await proxy.close();
      }
    });

    test(
        'returns 502 Bad Gateway instead of truncated 0-byte 206 when upstream fails persistently',
        () async {
      final always403 = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      always403.listen((req) async {
        req.response.statusCode = HttpStatus.forbidden;
        await req.response.close();
      });

      final proxy = LocalStreamProxy((videoId,
          {required lowDataMode, bool forceRefresh = false}) async {
        return ProxyStreamSource(
          url: Uri.parse('http://127.0.0.1:${always403.port}/videoplayback?c=IOS'),
          totalBytes: payload.length,
          mimeType: 'audio/mp4',
        );
      }, allowInsecureLoopbackUpstream: true);

      final client = HttpClient();
      try {
        final proxyUri = await proxy.uriFor('fail123');
        final req = await client.getUrl(proxyUri);
        req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-63');
        final resp = await req.close();
        await resp.drain<void>();

        expect(resp.statusCode, HttpStatus.badGateway);
      } finally {
        client.close(force: true);
        await proxy.close();
        await always403.close(force: true);
      }
    });

    test(
        'recomputes Content-Length and Content-Range when 403 refresh switches to fallback stream of different size',
        () async {
      return403Once = true;
      final proxy = LocalStreamProxy((videoId,
          {required lowDataMode, bool forceRefresh = false}) async {
        if (!forceRefresh) {
          return ProxyStreamSource(
            url: Uri.parse('http://127.0.0.1:$upstreamPort/videoplayback?c=IOS'),
            totalBytes: 2048,
            mimeType: 'audio/mp4',
          );
        }
        return ProxyStreamSource(
          url: Uri.parse('http://127.0.0.1:$upstreamPort/videoplayback?c=IOS'),
          totalBytes: payload.length,
          mimeType: 'audio/mp4',
        );
      }, allowInsecureLoopbackUpstream: true);

      final client = HttpClient();
      try {
        final proxyUri = await proxy.uriFor('resize123');
        final req = await client.getUrl(proxyUri);
        req.headers.set(HttpHeaders.rangeHeader, 'bytes=100-');
        final resp = await req.close();
        final body = await resp.fold<List<int>>(<int>[], (a, b) => a..addAll(b));

        expect(resp.statusCode, HttpStatus.partialContent);
        expect(resp.contentLength, 924);
        expect(
          resp.headers.value(HttpHeaders.contentRangeHeader),
          'bytes 100-1023/1024',
        );
        expect(body, payload.sublist(100));
      } finally {
        client.close(force: true);
        await proxy.close();
      }
    });

    test('enforces session token, Host header, videoId format, and HTTPS upstream policy', () async {
      final proxy = LocalStreamProxy((videoId,
          {required lowDataMode, bool forceRefresh = false}) async {
        return ProxyStreamSource(
          url: Uri.parse('http://127.0.0.1:$upstreamPort/videoplayback?c=ANDROID'),
          totalBytes: payload.length,
          mimeType: 'audio/mp4',
        );
      });

      final client = HttpClient();
      try {
        expect(
          () => proxy.uriFor('../bad'),
          throwsArgumentError,
        );
        expect(
          LocalStreamProxy.isAllowedUpstreamUrl(
            Uri.parse('http://rr1.googlevideo.com/videoplayback'),
          ),
          isFalse,
        );
        expect(
          LocalStreamProxy.isAllowedUpstreamUrl(
            Uri.parse('https://127.0.0.1/videoplayback'),
          ),
          isFalse,
        );
        expect(
          LocalStreamProxy.isAllowedUpstreamUrl(
            Uri.parse('https://evil.example/videoplayback'),
          ),
          isFalse,
        );
        expect(
          LocalStreamProxy.isAllowedUpstreamUrl(
            Uri.parse('https://rr1---sn-abc.googlevideo.com/videoplayback'),
          ),
          isTrue,
        );

        final proxyUri = await proxy.uriFor('sec12345');

        // Missing token -> 403
        final noTokUri = proxyUri.replace(queryParameters: {'id': 'sec12345'});
        final noTokReq = await client.getUrl(noTokUri);
        final noTokResp = await noTokReq.close();
        await noTokResp.drain<void>();
        expect(noTokResp.statusCode, HttpStatus.forbidden);

        // Wrong Host header -> 403
        final badHostReq = await client.getUrl(proxyUri);
        badHostReq.headers.set(HttpHeaders.hostHeader, 'evil.example');
        final badHostResp = await badHostReq.close();
        await badHostResp.drain<void>();
        expect(badHostResp.statusCode, HttpStatus.forbidden);

        // Valid token & Host, but default proxy rejects http://127.0.0.1 upstream -> 502
        final req = await client.getUrl(proxyUri);
        final resp = await req.close();
        await resp.drain<void>();
        expect(resp.statusCode, HttpStatus.badGateway);
      } finally {
        client.close(force: true);
        await proxy.close();
      }
    });
  });

  group('InnerTubePlayerExtractor', () {
    test(
        'extracts visitorData, falls back across clients, prefers audio/mp4, and probes stream',
        () async {
      String? capturedVisitorHeader;
      String? capturedProbeUa;
      var playerCalls = 0;

      final capturedProbeRanges = <String?>[];
      final playerClientVersions = <String?>[];

      final mockClient = MockClient((request) async {
        final urlStr = request.url.toString();
        if (urlStr.contains('sw.js_data')) {
          return http.Response(
            ")]}'\n[[null,null,[\"Cgs2bld3amF3eE11OCj4xO_YBjIKCgJUUhIEGgAg\"]]]",
            200,
          );
        }
        if (urlStr.contains('/youtubei/v1/player')) {
          playerCalls++;
          capturedVisitorHeader = request.headers['X-Goog-Visitor-Id'];
          playerClientVersions.add(request.headers['X-YouTube-Client-Version']);
          if (playerCalls == 1) {
            return http.Response(
              jsonEncode(<String, Object>{
                'playabilityStatus': <String, Object>{
                  'status': 'LOGIN_REQUIRED',
                },
              }),
              200,
            );
          }
          return http.Response(
            jsonEncode(<String, Object>{
              'playabilityStatus': <String, Object>{'status': 'OK'},
              'streamingData': <String, Object>{
                'adaptiveFormats': <Map<String, Object>>[
                  <String, Object>{
                    'itag': 251,
                    'mimeType': 'audio/webm; codecs="opus"',
                    'bitrate': 160000,
                    'contentLength': '4000000',
                    'url': 'https://rr1.googlevideo.com/videoplayback?itag=251&c=VISIONOS',
                  },
                  <String, Object>{
                    'itag': 140,
                    'mimeType': 'audio/mp4; codecs="mp4a.40.2"',
                    'bitrate': 128000,
                    'contentLength': '3200000',
                    'url': 'https://rr1.googlevideo.com/videoplayback?itag=140&c=VISIONOS',
                  },
                ],
              },
            }),
            200,
          );
        }
        if (urlStr.contains('googlevideo.com/videoplayback')) {
          capturedProbeUa = request.headers[HttpHeaders.userAgentHeader];
          capturedProbeRanges.add(request.headers[HttpHeaders.rangeHeader]);
          return http.Response('ftypdash', 206);
        }
        return http.Response('not found', 404);
      });

      final extractor = InnerTubePlayerExtractor(httpClient: mockClient);
      try {
        final sources = await extractor.extractStreams(
          'aScyb3PYd-g',
          lowDataMode: false,
        );

        expect(playerCalls, 2);
        expect(playerClientVersions, ['1.02', '0.1']);
        expect(
          capturedVisitorHeader,
          'Cgs2bld3amF3eE11OCj4xO_YBjIKCgJUUhIEGgAg',
        );
        expect(sources.length, 2);
        expect(sources.first.cleanMimeType, 'audio/mp4');
        expect(sources.first.totalBytes, 3200000);
        expect(sources.first.supportsUnboundedPlayback, isTrue);
        expect(
          sources.first.effectiveUserAgent,
          LocalStreamProxy.visionOs01UserAgent,
        );
        expect(capturedProbeUa, LocalStreamProxy.visionOs01UserAgent);
        expect(capturedProbeRanges, ['bytes=0-15', 'bytes=524288-524303']);
      } finally {
        extractor.dispose();
      }
    });

    test(
        '2-offset probe rejects client returning 206 at 0-15 and 403 at 524288-524303 and falls back',
        () async {
      var playerCalls = 0;
      final probedByHost = <String, List<String?>>{};

      final mockClient = MockClient((request) async {
        final urlStr = request.url.toString();
        if (urlStr.contains('sw.js_data')) {
          return http.Response(
            ")]}'\n[[null,null,[\"Cgs2bld3amF3eE11OCj4xO_YBjIKCgJUUhIEGgAg\"]]]",
            200,
          );
        }
        if (urlStr.contains('/youtubei/v1/player')) {
          playerCalls++;
          final host = playerCalls == 1 ? 'bad-client.googlevideo.com' : 'good-client.googlevideo.com';
          final clientParam = playerCalls == 1 ? 'IOS' : 'VISIONOS';
          return http.Response(
            jsonEncode(<String, Object>{
              'playabilityStatus': <String, Object>{'status': 'OK'},
              'streamingData': <String, Object>{
                'adaptiveFormats': <Map<String, Object>>[
                  <String, Object>{
                    'itag': 140,
                    'mimeType': 'audio/mp4; codecs="mp4a.40.2"',
                    'bitrate': 128000,
                    'contentLength': '3200000',
                    'url': 'https://$host/videoplayback?itag=140&c=$clientParam',
                  },
                ],
              },
            }),
            200,
          );
        }
        if (urlStr.contains('googlevideo.com/videoplayback')) {
          final host = request.url.host;
          final range = request.headers[HttpHeaders.rangeHeader];
          probedByHost.putIfAbsent(host, () => <String?>[]).add(range);
          if (host == 'bad-client.googlevideo.com') {
            if (range == 'bytes=0-15') {
              return http.Response('ftypdash01234567', 206);
            }
            if (range == 'bytes=524288-524303') {
              return http.Response('Forbidden', 403);
            }
          }
          return http.Response('ftypdash01234567', 206);
        }
        return http.Response('not found', 404);
      });

      final extractor = InnerTubePlayerExtractor(httpClient: mockClient);
      try {
        final sources = await extractor.extractStreams(
          'LskmvtttYjQ',
          lowDataMode: false,
        );

        expect(playerCalls, 2);
        expect(probedByHost['bad-client.googlevideo.com'], [
          'bytes=0-15',
          'bytes=524288-524303',
        ]);
        expect(probedByHost['good-client.googlevideo.com'], [
          'bytes=0-15',
          'bytes=524288-524303',
        ]);
        expect(sources.length, 1);
        expect(sources.first.url.host, 'good-client.googlevideo.com');
        expect(sources.first.supportsUnboundedPlayback, isTrue);
      } finally {
        extractor.dispose();
      }
    });
  });
}
