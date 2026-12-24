import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:just_audio/just_audio.dart';
import 'package:ytm_terminal/models/track.dart';
import 'package:ytm_terminal/services/local_store.dart';
import 'package:ytm_terminal/services/player_controller.dart';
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
        'extracts visitorData, falls back across clients, prefers highest quality (Opus 160k > AAC 128k), and probes stream',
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
        expect(sources.first.cleanMimeType, 'audio/webm');
        expect(sources.first.totalBytes, 4000000);
        expect(sources.first.qualityLabel, 'OPUS 160k');
        expect(sources[1].cleanMimeType, 'audio/mp4');
        expect(sources[1].totalBytes, 3200000);
        expect(sources[1].qualityLabel, 'AAC 128k');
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

    test('remembers last winning VISIONOS/ANDROID_VR client and tries it first on next track',
        () async {
      final attemptOrder = <String>[];
      var callNum = 0;

      final mockClient = MockClient((request) async {
        final urlStr = request.url.toString();
        if (urlStr.contains('sw.js_data')) {
          return http.Response(
            ")]}'\n[[null,null,[\"Cgs2bld3amF3eE11OCj4xO_YBjIKCgJUUhIEGgAg\"]]]",
            200,
          );
        }
        if (urlStr.contains('/youtubei/v1/player')) {
          callNum++;
          final ver = request.headers['X-YouTube-Client-Version'] ?? '';
          attemptOrder.add(ver);
          // First track: only ANDROID_VR 1.65.10 succeeds.
          if (ver != '1.65.10') {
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
                    'itag': 140,
                    'mimeType': 'audio/mp4; codecs="mp4a.40.2"',
                    'bitrate': 128000,
                    'contentLength': '3200000',
                    'url': 'https://vr.googlevideo.com/videoplayback?itag=140&c=ANDROID_VR',
                  },
                ],
              },
            }),
            200,
          );
        }
        if (urlStr.contains('googlevideo.com/videoplayback')) {
          return http.Response('ftypdash01234567', 206);
        }
        return http.Response('not found', 404);
      });

      final extractor = InnerTubePlayerExtractor(httpClient: mockClient);
      try {
        final s1 = await extractor.extractStreams('trackOne1', lowDataMode: false);
        expect(s1, isNotEmpty);
        expect(extractor.debugLastWinningClient, 'ANDROID_VR/1.65.10');
        expect(attemptOrder, ['1.02', '0.1', '1.65.10']);

        attemptOrder.clear();
        callNum = 0;
        final s2 = await extractor.extractStreams('trackTwo2', lowDataMode: false);
        expect(s2, isNotEmpty);
        expect(callNum, 1);
        expect(attemptOrder, ['1.65.10']);
      } finally {
        extractor.dispose();
      }
    });

    test('parallel 2-offset probe short-circuits immediately when second offset fails',
        () async {
      final mockClient = MockClient((request) async {
        final urlStr = request.url.toString();
        if (urlStr.contains('sw.js_data')) {
          return http.Response(
            ")]}'\n[[null,null,[\"Cgs2bld3amF3eE11OCj4xO_YBjIKCgJUUhIEGgAg\"]]]",
            200,
          );
        }
        if (urlStr.contains('/youtubei/v1/player')) {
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
                    'url': 'https://slow.googlevideo.com/videoplayback?itag=140&c=VISIONOS',
                  },
                ],
              },
            }),
            200,
          );
        }
        if (urlStr.contains('googlevideo.com/videoplayback')) {
          final range = request.headers[HttpHeaders.rangeHeader];
          if (range == 'bytes=0-15') {
            await Future<void>.delayed(const Duration(milliseconds: 500));
            return http.Response('ftypdash01234567', 206);
          }
          if (range == 'bytes=524288-524303') {
            return http.Response('Forbidden', 403);
          }
        }
        return http.Response('not found', 404);
      });

      final extractor = InnerTubePlayerExtractor(httpClient: mockClient);
      try {
        final sw = Stopwatch()..start();
        final sources = await extractor.extractStreams('shortCirc1', lowDataMode: false);
        sw.stop();
        expect(sources, isEmpty);
        // Would take >= 3000ms (6 clients * 500ms) if probes waited serially.
        expect(sw.elapsedMilliseconds, lessThan(2000));
      } finally {
        extractor.dispose();
      }
    });

    test('coalesces concurrent fetchVisitorData calls and caches for TTL',
        () async {
      var visitorCalls = 0;
      final mockClient = MockClient((request) async {
        if (request.url.toString().contains('sw.js_data')) {
          visitorCalls++;
          await Future<void>.delayed(const Duration(milliseconds: 50));
          return http.Response(
            ")]}'\n[[null,null,[\"Cgs2bld3amF3eE11OCj4xO_YBjIKCgJUUhIEGgAg\"]]]",
            200,
          );
        }
        return http.Response('not found', 404);
      });

      final extractor = InnerTubePlayerExtractor(httpClient: mockClient);
      try {
        final results = await Future.wait([
          extractor.fetchVisitorData(),
          extractor.fetchVisitorData(),
          extractor.fetchVisitorData(),
        ]);
        expect(visitorCalls, 1);
        expect(results.toSet(), {'Cgs2bld3amF3eE11OCj4xO_YBjIKCgJUUhIEGgAg'});

        // Cached hit does not call network again.
        final cached = await extractor.fetchVisitorData();
        expect(cached, 'Cgs2bld3amF3eE11OCj4xO_YBjIKCgJUUhIEGgAg');
        expect(visitorCalls, 1);
      } finally {
        extractor.dispose();
      }
    });
  });

  group('LocalStreamProxy chunk cache & StreamService coalescing', () {
    test('prefetchFirstChunk serves chunk 0 from RAM without duplicate upstream fetch and enforces 2 MB cap',
        () async {
      const chunk = LocalStreamProxy.chunkSizeBytes;
      final data = List<int>.generate(chunk, (i) => i % 251);
      var upstreamHits = 0;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        upstreamHits++;
        req.response.statusCode = HttpStatus.partialContent;
        req.response.headers.set(HttpHeaders.contentTypeHeader, 'audio/mp4');
        req.response.contentLength = data.length;
        req.response.add(data);
        await req.response.close();
      });

      final proxy = LocalStreamProxy((videoId,
          {required lowDataMode, bool forceRefresh = false}) async {
        return ProxyStreamSource(
          url: Uri.parse('http://127.0.0.1:${server.port}/videoplayback?c=VISIONOS&id=$videoId'),
          totalBytes: data.length,
          mimeType: 'audio/mp4',
        );
      }, allowInsecureLoopbackUpstream: true);

      final client = HttpClient();
      try {
        await proxy.prefetchFirstChunk('cache123');
        expect(upstreamHits, 1);
        expect(proxy.debugCachedChunkBytes, chunk);

        final uri = await proxy.uriFor('cache123');
        final req = await client.getUrl(uri);
        final resp = await req.close();
        final body = await resp.fold<List<int>>(<int>[], (a, b) => a..addAll(b));

        expect(resp.statusCode, HttpStatus.ok);
        expect(body, data);
        expect(upstreamHits, 1); // Served straight from RAM cache!

        // Prefetch 5 distinct 512 KB chunks (2.5 MB total) -> cap stays <= 2 MB.
        for (var i = 0; i < 5; i++) {
          await proxy.prefetchFirstChunk('captest$i');
        }
        expect(proxy.debugCachedChunkBytes, lessThanOrEqualTo(LocalStreamProxy.maxChunkCacheBytes));
        expect(proxy.debugCachedChunkCount, 4);

        // invalidateVideo evicts only that video's cached chunk.
        proxy.invalidateVideo('captest4');
        expect(proxy.debugCachedChunkCount, 3);
      } finally {
        client.close(force: true);
        await proxy.close();
        await server.close(force: true);
      }
    });

    test('StreamService coalesces concurrent resolveAudioSources calls for same videoId',
        () async {
      var playerCalls = 0;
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
          await Future<void>.delayed(const Duration(milliseconds: 60));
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
                    'url': 'https://rr1.googlevideo.com/videoplayback?itag=140&c=VISIONOS',
                  },
                ],
              },
            }),
            200,
          );
        }
        if (urlStr.contains('googlevideo.com/videoplayback')) {
          return http.Response('ftypdash01234567', 206);
        }
        return http.Response('not found', 404);
      });

      final service = StreamService(
        innerTube: InnerTubePlayerExtractor(httpClient: mockClient),
      );
      try {
        final results = await Future.wait([
          service.resolveAudioSources('coalesce1'),
          service.resolveAudioSources('coalesce1'),
          service.resolveAudioSources('coalesce1'),
        ]);
        expect(playerCalls, 1);
        expect(results[0].first.url, results[1].first.url);
        expect(results[1].first.url, results[2].first.url);
      } finally {
        service.dispose();
      }
    });

    test('ranks Opus vs AAC by quality/bitrate/sampleRate in high mode and picks lowest in lowDataMode',
        () async {
      final formats = <Map<String, Object>>[
        <String, Object>{
          'itag': 139,
          'mimeType': 'audio/mp4; codecs="mp4a.40.5"',
          'bitrate': 48000,
          'audioSampleRate': '22050',
          'audioQuality': 'AUDIO_QUALITY_LOW',
          'contentLength': '1200000',
          'url': 'https://rr1.googlevideo.com/videoplayback?itag=139&c=VISIONOS',
        },
        <String, Object>{
          'itag': 140,
          'mimeType': 'audio/mp4; codecs="mp4a.40.2"',
          'bitrate': 128000,
          'audioSampleRate': '44100',
          'audioQuality': 'AUDIO_QUALITY_MEDIUM',
          'contentLength': '3200000',
          'url': 'https://rr1.googlevideo.com/videoplayback?itag=140&c=VISIONOS',
        },
        <String, Object>{
          'itag': 251,
          'mimeType': 'audio/webm; codecs="opus"',
          'bitrate': 160000,
          'audioSampleRate': '48000',
          'audioQuality': 'AUDIO_QUALITY_MEDIUM',
          'contentLength': '4000000',
          'url': 'https://rr1.googlevideo.com/videoplayback?itag=251&c=VISIONOS',
        },
        <String, Object>{
          'itag': 141,
          'mimeType': 'audio/mp4; codecs="mp4a.40.2"',
          'bitrate': 256000,
          'audioSampleRate': '44100',
          'audioQuality': 'AUDIO_QUALITY_HIGH',
          'contentLength': '6400000',
          'url': 'https://rr1.googlevideo.com/videoplayback?itag=141&c=VISIONOS',
        },
      ];

      final mockClient = MockClient((request) async {
        final urlStr = request.url.toString();
        if (urlStr.contains('sw.js_data')) {
          return http.Response(
            ")]}'\n[[null,null,[\"Cgs2bld3amF3eE11OCj4xO_YBjIKCgJUUhIEGgAg\"]]]",
            200,
          );
        }
        if (urlStr.contains('/youtubei/v1/player')) {
          return http.Response(
            jsonEncode(<String, Object>{
              'playabilityStatus': <String, Object>{'status': 'OK'},
              'streamingData': <String, Object>{'adaptiveFormats': formats},
            }),
            200,
          );
        }
        if (urlStr.contains('googlevideo.com/videoplayback')) {
          return http.Response('ftypdash01234567', 206);
        }
        return http.Response('not found', 404);
      });

      final extractor = InnerTubePlayerExtractor(httpClient: mockClient);
      try {
        final highSources =
            await extractor.extractStreams('rankHigh1', lowDataMode: false);
        expect(highSources.map((s) => s.itag).toList(), [141, 251, 140, 139]);
        expect(highSources.first.qualityLabel, 'AAC 256k');
        expect(highSources[1].qualityLabel, 'OPUS 160k');
        expect(highSources[1].cleanMimeType, 'audio/webm');

        final lowSources =
            await extractor.extractStreams('rankLow01', lowDataMode: true);
        expect(lowSources.map((s) => s.itag).toList(), [139, 140, 251, 141]);
        expect(lowSources.first.qualityLabel, 'AAC 48k');
      } finally {
        extractor.dispose();
      }
    });

    test('high mode prefers Opus 160k over AAC 128k and never downgrades to 48k when higher exists',
        () async {
      final formats = <Map<String, Object>>[
        <String, Object>{
          'itag': 139,
          'mimeType': 'audio/mp4; codecs="mp4a.40.5"',
          'bitrate': 48000,
          'audioQuality': 'AUDIO_QUALITY_ULTRALOW',
          'contentLength': '1200000',
          'url': 'https://rr1.googlevideo.com/videoplayback?itag=139&c=VISIONOS',
        },
        <String, Object>{
          'itag': 251,
          'mimeType': 'audio/webm; codecs="opus"',
          'bitrate': 160000,
          'audioSampleRate': '48000',
          'audioQuality': 'AUDIO_QUALITY_MEDIUM',
          'contentLength': '4000000',
          'url': 'https://rr1.googlevideo.com/videoplayback?itag=251&c=VISIONOS',
        },
        <String, Object>{
          'itag': 140,
          'mimeType': 'audio/mp4; codecs="mp4a.40.2"',
          'bitrate': 128000,
          'audioSampleRate': '44100',
          'audioQuality': 'AUDIO_QUALITY_MEDIUM',
          'contentLength': '3200000',
          'url': 'https://rr1.googlevideo.com/videoplayback?itag=140&c=VISIONOS',
        },
      ];

      final mockClient = MockClient((request) async {
        final urlStr = request.url.toString();
        if (urlStr.contains('sw.js_data')) {
          return http.Response(
            ")]}'\n[[null,null,[\"Cgs2bld3amF3eE11OCj4xO_YBjIKCgJUUhIEGgAg\"]]]",
            200,
          );
        }
        if (urlStr.contains('/youtubei/v1/player')) {
          return http.Response(
            jsonEncode(<String, Object>{
              'playabilityStatus': <String, Object>{'status': 'OK'},
              'streamingData': <String, Object>{'adaptiveFormats': formats},
            }),
            200,
          );
        }
        if (urlStr.contains('googlevideo.com/videoplayback')) {
          return http.Response('ftypdash01234567', 206);
        }
        return http.Response('not found', 404);
      });

      final extractor = InnerTubePlayerExtractor(httpClient: mockClient);
      try {
        final sources =
            await extractor.extractStreams('opusWin01', lowDataMode: false);
        expect(sources.first.itag, 251);
        expect(sources.first.cleanMimeType, 'audio/webm');
        expect(sources.last.itag, 139);
      } finally {
        extractor.dispose();
      }
    });

    test('LocalStreamProxy preserves exact audio/webm Content-Type for Opus streams',
        () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        req.response.statusCode = HttpStatus.partialContent;
        req.response.headers.set(HttpHeaders.contentTypeHeader, 'audio/webm');
        req.response.contentLength = 16;
        req.response.add(List<int>.filled(16, 42));
        await req.response.close();
      });

      final proxy = LocalStreamProxy((videoId,
          {required lowDataMode, bool forceRefresh = false}) async {
        return ProxyStreamSource(
          url: Uri.parse(
            'http://127.0.0.1:${server.port}/videoplayback?c=VISIONOS',
          ),
          totalBytes: 16,
          mimeType: 'audio/webm; codecs="opus"',
          bitrate: 160000,
        );
      }, allowInsecureLoopbackUpstream: true);

      final client = HttpClient();
      try {
        final uri = await proxy.uriFor('opus1234');
        final req = await client.getUrl(uri);
        req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-15');
        final resp = await req.close();
        await resp.drain<void>();
        expect(resp.statusCode, HttpStatus.partialContent);
        expect(resp.headers.value(HttpHeaders.contentTypeHeader), 'audio/webm');
      } finally {
        client.close(force: true);
        await proxy.close();
        await server.close(force: true);
      }
    });

    test('lowDataMode skips chunk-0 RAM prefetch while still caching resolved URL metadata',
        () async {
      var proxyFetchCalls = 0;
      final mockClient = MockClient((request) async {
        final urlStr = request.url.toString();
        if (urlStr.contains('sw.js_data')) {
          return http.Response(
            ")]}'\n[[null,null,[\"Cgs2bld3amF3eE11OCj4xO_YBjIKCgJUUhIEGgAg\"]]]",
            200,
          );
        }
        if (urlStr.contains('/youtubei/v1/player')) {
          return http.Response(
            jsonEncode(<String, Object>{
              'playabilityStatus': <String, Object>{'status': 'OK'},
              'streamingData': <String, Object>{
                'adaptiveFormats': <Map<String, Object>>[
                  <String, Object>{
                    'itag': 139,
                    'mimeType': 'audio/mp4; codecs="mp4a.40.5"',
                    'bitrate': 48000,
                    'contentLength': '1200000',
                    'url': 'https://rr1.googlevideo.com/videoplayback?itag=139&c=VISIONOS',
                  },
                ],
              },
            }),
            200,
          );
        }
        if (urlStr.contains('googlevideo.com/videoplayback')) {
          return http.Response('ftypdash01234567', 206);
        }
        return http.Response('not found', 404);
      });

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        proxyFetchCalls++;
        req.response.statusCode = HttpStatus.partialContent;
        req.response.contentLength = 16;
        req.response.add(List<int>.filled(16, 1));
        await req.response.close();
      });

      final proxy = LocalStreamProxy((videoId,
          {required lowDataMode, bool forceRefresh = false}) async {
        return ProxyStreamSource(
          url: Uri.parse(
            'http://127.0.0.1:${server.port}/videoplayback?c=VISIONOS',
          ),
          totalBytes: 16,
          mimeType: 'audio/mp4',
        );
      }, allowInsecureLoopbackUpstream: true);

      final service = StreamService(
        innerTube: InnerTubePlayerExtractor(httpClient: mockClient),
        proxy: proxy,
      );
      try {
        await service.prefetchTrack('lowpref01', lowDataMode: true);
        expect(service.debugCacheSize, 1);
        expect(
          service.getCachedQualityLabel('lowpref01', lowDataMode: true),
          'AAC 48k',
        );
        expect(proxyFetchCalls, 0);
        expect(service.debugProxyCachedChunkCount, 0);
        expect(service.debugProxyCachedChunkBytes, 0);

        await service.prefetchTrack('highpref1', lowDataMode: false);
        expect(proxyFetchCalls, 1);
        expect(service.debugProxyCachedChunkCount, 1);
      } finally {
        service.dispose();
        await server.close(force: true);
      }
    });

    test('StreamService sanitizes errors and rejects control chars / leading dash in URLs',
        () {
      expect(
        LocalStreamProxy.hasUnsafeCharsOrLeadingDash('-http://evil'),
        isTrue,
      );
      expect(
        LocalStreamProxy.hasUnsafeCharsOrLeadingDash(
          'https://rr1.googlevideo.com/videoplayback\r\nX-Inject: 1',
        ),
        isTrue,
      );
      expect(
        LocalStreamProxy.isAllowedUpstreamUrl(
          Uri.parse('https://user:pass@rr1.googlevideo.com/videoplayback'),
        ),
        isFalse,
      );
      expect(
        LocalStreamProxy.isAllowedUpstreamUrl(
          Uri.parse('https://rr1.googlevideo.com/videoplayback?a=1\n2'),
        ),
        isFalse,
      );

      final sanitizedState = StreamService.sanitizeErrorMessage(
        StateError(
          'Failed fetching https://rr1.googlevideo.com/videoplayback?sig=TOP_SECRET\r\nbad',
        ),
      );
      expect(sanitizedState, isNot(contains('TOP_SECRET')));
      expect(sanitizedState, isNot(contains('googlevideo.com')));
      expect(sanitizedState, contains('[url]'));

      final sanitizedGeneric = StreamService.sanitizeErrorMessage(
        const SocketException(
          'Connection reset https://rr1.googlevideo.com/videoplayback?sig=LEAK',
        ),
      );
      expect(sanitizedGeneric, isNot(contains('LEAK')));
      expect(sanitizedGeneric, isNot(contains('googlevideo.com')));
    });

    test('PlayerController.playArtistShuffled deduplicates and shuffles tracks',
        () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        req.response.statusCode = HttpStatus.partialContent;
        req.response.contentLength = 16;
        req.response.add(List<int>.filled(16, 1));
        await req.response.close();
      });
      final mockClient = MockClient((request) async {
        final urlStr = request.url.toString();
        if (urlStr.contains('sw.js_data')) {
          return http.Response(
            ")]}'\n[[null,null,[\"Cgs2bld3amF3eE11OCj4xO_YBjIKCgJUUhIEGgAg\"]]]",
            200,
          );
        }
        if (urlStr.contains('/youtubei/v1/player')) {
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
                ],
              },
            }),
            200,
          );
        }
        if (urlStr.contains('googlevideo.com/videoplayback')) {
          return http.Response('ftypdash01234567', 206);
        }
        return http.Response('not found', 404);
      });
      final proxy = LocalStreamProxy((videoId,
          {required lowDataMode, bool forceRefresh = false}) async {
        return ProxyStreamSource(
          url: Uri.parse(
            'http://127.0.0.1:${server.port}/videoplayback?c=VISIONOS',
          ),
          totalBytes: 16,
          mimeType: 'audio/webm',
        );
      }, allowInsecureLoopbackUpstream: true);
      final service = StreamService(
        innerTube: InnerTubePlayerExtractor(httpClient: mockClient),
        proxy: proxy,
      );
      final controller = PlayerController(
        streamService: service,
        player: _NoopAudioPlayer(),
      );
      try {
        final tracks = <Track>[
          const Track(videoId: 'vid0001', title: 'One', artist: 'Artist A'),
          const Track(videoId: 'vid0002', title: 'Two', artist: 'Artist A'),
          const Track(videoId: 'vid0001', title: 'One Dup', artist: 'Artist A'),
          const Track(videoId: 'vid0003', title: 'Three', artist: 'Artist A'),
          const Track(videoId: '', title: 'Empty', artist: 'Artist A'),
        ];

        final count = await controller.playArtistShuffled(
          tracks,
          artistName: 'Artist A',
        );
        expect(count, 3);
        expect(controller.queue.length, 3);
        expect(
          controller.queue.map((t) => t.videoId).toSet(),
          {'vid0001', 'vid0002', 'vid0003'},
        );
        expect(controller.currentIndex, 0);
        expect(controller.currentAudioQualityLabel, 'OPUS 160k');
        expect(
          await controller.playArtistShuffled(const <Track>[]),
          0,
        );
      } finally {
        controller.dispose();
        await server.close(force: true);
      }
    });
  });

  group('PlayerController shuffle helpers', () {
    test('shuffleTrackList deduplicates, filters empty/blocked, preserves input', () {
      const t1 = Track(videoId: 'vid0001', title: 'One', artist: 'Alpha');
      const t2 = Track(videoId: 'vid0002', title: 'Two', artist: 'Blocked');
      const t3 = Track(videoId: 'vid0001', title: 'One Dup', artist: 'Alpha');
      const t4 = Track(videoId: '  ', title: 'Blank', artist: 'Alpha');
      const t5 = Track(videoId: 'vid0003', title: 'Three', artist: 'Beta');
      const t6 = Track(videoId: 'vid0004', title: 'Four', artist: 'Gamma');
      const t7 = Track(videoId: 'vid0005', title: 'Five', artist: 'Delta');
      final original = <Track>[t1, t2, t3, t4, t5, t6, t7];

      expect(PlayerController.shuffleTrackList(const <Track>[]), isEmpty);
      expect(
        PlayerController.shuffleTrackList(const <Track>[t1]),
        const <Track>[t1],
      );

      final result = PlayerController.shuffleTrackList(
        original,
        isBlocked: (t) => t.artist == 'Blocked',
        random: Random(42),
      );
      expect(result.length, 4);
      expect(
        result.map((t) => t.videoId).toSet(),
        {'vid0001', 'vid0003', 'vid0004', 'vid0005'},
      );
      expect(result.any((t) => t.artist == 'Blocked'), isFalse);
      // Original list must remain untouched.
      expect(original.length, 7);
      expect(original[0].videoId, 'vid0001');
      expect(original[1].videoId, 'vid0002');
      // Deterministic with fixed seed.
      final result2 = PlayerController.shuffleTrackList(
        original,
        isBlocked: (t) => t.artist == 'Blocked',
        random: Random(42),
      );
      expect(
        result2.map((t) => t.videoId).toList(),
        result.map((t) => t.videoId).toList(),
      );
    });

    test('playShuffled filters blockedArtists, sets queue, delegates from playArtistShuffled, and ignores empty/all-blocked',
        () async {
      final store = _FakeShuffleLocalStore(
        blocked: const <BlockedArtist>[
          BlockedArtist(artistKey: 'name:bad artist', name: 'Bad Artist'),
        ],
      );
      final stream = _FakePrefetchStreamService();
      final controller = PlayerController(
        localStore: store,
        streamService: stream,
        player: _NoopAudioPlayer(),
      );
      try {
        await controller.refreshLibrary();
        final tracks = <Track>[
          const Track(videoId: 's00001', title: 'Good 1', artist: 'Good A'),
          const Track(videoId: 's00002', title: 'Bad', artist: 'Bad Artist'),
          const Track(videoId: 's00003', title: 'Collab', artist: 'Good A feat. Bad Artist'),
          const Track(videoId: 's00001', title: 'Good 1 Dup', artist: 'Good A'),
          const Track(videoId: 's00004', title: 'Good 2', artist: 'Good B'),
        ];

        final count = await controller.playShuffled(tracks, label: 'Favoriler');
        expect(count, 2);
        expect(controller.queue.length, 2);
        expect(
          controller.queue.map((t) => t.videoId).toSet(),
          {'s00001', 's00004'},
        );
        expect(controller.currentIndex, 0);
        expect(controller.currentTrack, isNotNull);

        // Empty or all-blocked inputs return 0 and preserve existing queue.
        final prevQueueIds = controller.queue.map((t) => t.videoId).toList();
        expect(await controller.playShuffled(const <Track>[]), 0);
        expect(
          await controller.playShuffled(const <Track>[
            Track(videoId: 'b00001', title: 'Blocked Only', artist: 'Bad Artist'),
          ]),
          0,
        );
        expect(controller.queue.map((t) => t.videoId).toList(), prevQueueIds);
        expect(controller.currentIndex, 0);

        // Backwards-compatible wrapper delegates properly.
        final artistCount = await controller.playArtistShuffled(
          tracks,
          artistName: 'Good A',
        );
        expect(artistCount, 2);
        expect(controller.queue.length, 2);
      } finally {
        controller.dispose();
      }
    });

    test('shuffleQueue handles 0/1/2 items, idle whole-queue shuffle, preserves active track, removes blocked/dups, and refreshes prefetch',
        () async {
      final store = _FakeShuffleLocalStore(
        blocked: const <BlockedArtist>[
          BlockedArtist(artistKey: 'name:blocked', name: 'Blocked'),
        ],
      );
      final stream = _FakePrefetchStreamService();
      final controller = PlayerController(
        localStore: store,
        streamService: stream,
        player: _NoopAudioPlayer(),
      );
      var notifications = 0;
      controller.addListener(() => notifications++);

      try {
        await controller.refreshLibrary();

        // 0 items
        expect(controller.canShuffleQueue, isFalse);
        notifications = 0;
        expect(controller.shuffleQueue(), 0);
        expect(notifications, 0);

        // 1 item
        controller.addToQueue(
          const Track(videoId: 'q00001', title: 'A', artist: 'Art'),
        );
        expect(controller.canShuffleQueue, isFalse);
        notifications = 0;
        expect(controller.shuffleQueue(), 0);
        expect(notifications, 0);

        // 2 items while idle (currentIndex == -1) -> shuffles whole queue.
        controller.addToQueue(
          const Track(videoId: 'q00002', title: 'B', artist: 'Art'),
        );
        expect(controller.currentIndex, -1);
        expect(controller.canShuffleQueue, isTrue);
        notifications = 0;
        expect(controller.debugShuffleQueueWithRandom(Random(7)), 2);
        expect(notifications, 1);
        expect(controller.queue.length, 2);
        expect(
          controller.queue.map((t) => t.videoId).toSet(),
          {'q00001', 'q00002'},
        );

        // 2 items while playing index 0 -> only 1 upcoming, cannot shuffle upcoming.
        await controller.playTrack(
          const Track(videoId: 'p00001', title: 'Playing', artist: 'Art'),
          fromList: const <Track>[
            Track(videoId: 'p00001', title: 'Playing', artist: 'Art'),
            Track(videoId: 'p00002', title: 'Next Only', artist: 'Art'),
          ],
        );
        expect(controller.currentIndex, 0);
        expect(controller.canShuffleQueue, isFalse);
        notifications = 0;
        expect(controller.shuffleQueue(), 0);
        expect(notifications, 0);
        expect(controller.queue[0].videoId, 'p00001');

        // 5 items while playing index 1 -> prefix [0..1] stays untouched, upcoming shuffled & prefetched.
        await controller.playTrack(
          const Track(videoId: 't00002', title: 'T2', artist: 'Art'),
          fromList: const <Track>[
            Track(videoId: 't00001', title: 'T1', artist: 'Art'),
            Track(videoId: 't00002', title: 'T2', artist: 'Art'),
            Track(videoId: 't00003', title: 'T3', artist: 'Art'),
            Track(videoId: 't00004', title: 'T4', artist: 'Art'),
            Track(videoId: 't00005', title: 'T5', artist: 'Art'),
            Track(videoId: 't00006', title: 'T6', artist: 'Blocked'),
          ],
        );
        await Future<void>.delayed(Duration.zero);
        expect(controller.currentIndex, 1);
        expect(controller.canShuffleQueue, isTrue);
        final initialPrefetchForT3 = stream.shouldContinueByVideoId['t00003'];

        // Pick a seed that moves a different track than t00003 into index 2.
        Random? seedThatChangesNext;
        for (var s = 0; s < 50; s++) {
          final preview = PlayerController.shuffleTrackList(
            const <Track>[
              Track(videoId: 't00003', title: 'T3', artist: 'Art'),
              Track(videoId: 't00004', title: 'T4', artist: 'Art'),
              Track(videoId: 't00005', title: 'T5', artist: 'Art'),
            ],
            random: Random(s),
          );
          if (preview.first.videoId != 't00003') {
            seedThatChangesNext = Random(s);
            break;
          }
        }
        expect(seedThatChangesNext, isNotNull);

        stream.prefetchedIds.clear();
        notifications = 0;
        final shuffledCount =
            controller.debugShuffleQueueWithRandom(seedThatChangesNext!);
        await Future<void>.delayed(Duration.zero);

        expect(shuffledCount, 3); // t00006 (Blocked) removed
        expect(notifications, 1);
        expect(controller.currentIndex, 1);
        expect(controller.queue[0].videoId, 't00001');
        expect(controller.queue[1].videoId, 't00002');
        final newUpcomingIds =
            controller.queue.sublist(2).map((t) => t.videoId).toList();
        expect(newUpcomingIds.toSet(), {'t00003', 't00004', 't00005'});
        expect(newUpcomingIds.first, isNot('t00003'));
        expect(controller.statusMessage, 'Sıradaki 3 şarkı karıştırıldı');
        // Old in-flight prefetch was cancelled; new next track was prefetched.
        if (initialPrefetchForT3 != null) {
          expect(initialPrefetchForT3(), isFalse);
        }
        expect(stream.prefetchedIds, <String>[newUpcomingIds.first]);
      } finally {
        controller.dispose();
      }
    });
  });

  group('InnerTube loudnessDb parsing and gain clamping', () {
    test('parseLoudnessDb extracts loudnessDb with fallback and rejects invalid values', () {
      expect(
        InnerTubePlayerExtractor.parseLoudnessDb(<String, dynamic>{
          'playerConfig': <String, dynamic>{
            'audioConfig': <String, dynamic>{
              'loudnessDb': 3.5,
              'perceptualLoudnessDb': -10.0,
            },
          },
        }),
        3.5,
      );
      expect(
        InnerTubePlayerExtractor.parseLoudnessDb(<String, dynamic>{
          'playerConfig': <String, dynamic>{
            'audioConfig': <String, dynamic>{
              'loudnessDb': 4,
            },
          },
        }),
        4.0,
      );
      expect(
        InnerTubePlayerExtractor.parseLoudnessDb(<String, dynamic>{
          'playerConfig': <String, dynamic>{
            'audioConfig': <String, dynamic>{
              'loudnessDb': double.nan,
              'perceptualLoudnessDb': -2.25,
            },
          },
        }),
        -2.25,
      );
      expect(
        InnerTubePlayerExtractor.parseLoudnessDb(<String, dynamic>{
          'playerConfig': <String, dynamic>{
            'audioConfig': <String, dynamic>{
              'loudnessDb': double.infinity,
              'perceptualLoudnessDb': double.negativeInfinity,
            },
          },
        }),
        isNull,
      );
      expect(
        InnerTubePlayerExtractor.parseLoudnessDb(<String, dynamic>{
          'playerConfig': <String, dynamic>{
            'audioConfig': <String, dynamic>{
              'loudnessDb': '3.5',
            },
          },
        }),
        isNull,
      );
      expect(
        InnerTubePlayerExtractor.parseLoudnessDb(<String, dynamic>{}),
        isNull,
      );
    });

    test('loudnessDbToLinearGain clamps delta to [-12.0, 0.0] dB and handles NaN/Inf/null', () {
      expect(StreamService.loudnessDbToLinearGain(null), 1.0);
      expect(StreamService.loudnessDbToLinearGain(double.nan), 1.0);
      expect(StreamService.loudnessDbToLinearGain(double.infinity), 1.0);
      expect(StreamService.loudnessDbToLinearGain(double.negativeInfinity), 1.0);
      expect(StreamService.loudnessDbToLinearGain(0.0), 1.0);
      expect(StreamService.loudnessDbToLinearGain(-3.5), 1.0);
      expect(StreamService.loudnessDbToLinearGain(-24.0), 1.0);

      final gainPlus6 = StreamService.loudnessDbToLinearGain(6.0);
      expect(gainPlus6, closeTo(pow(10.0, -6.0 / 20.0).toDouble(), 1e-6));
      expect(gainPlus6, inInclusiveRange(0.25, 1.0));

      final gainPlus12 = StreamService.loudnessDbToLinearGain(12.0);
      final gainPlus25 = StreamService.loudnessDbToLinearGain(25.0);
      expect(gainPlus12, closeTo(pow(10.0, -12.0 / 20.0).toDouble(), 1e-6));
      expect(gainPlus25, gainPlus12);
      expect(gainPlus25, inInclusiveRange(0.25, 1.0));
    });

    test('extractStreams attaches loudnessDb and StreamService caches it', () async {
      final mockClient = MockClient((request) async {
        final urlStr = request.url.toString();
        if (urlStr.contains('sw.js_data')) {
          return http.Response(
            ")]}'\n[[null,null,[\"Cgs2bld3amF3eE11OCj4xO_YBjIKCgJUUhIEGgAg\"]]]",
            200,
          );
        }
        if (urlStr.contains('/youtubei/v1/player')) {
          return http.Response(
            jsonEncode(<String, Object>{
              'playabilityStatus': <String, Object>{'status': 'OK'},
              'playerConfig': <String, Object>{
                'audioConfig': <String, Object>{
                  'loudnessDb': 4.25,
                },
              },
              'streamingData': <String, Object>{
                'adaptiveFormats': <Map<String, Object>>[
                  <String, Object>{
                    'itag': 251,
                    'mimeType': 'audio/webm; codecs="opus"',
                    'bitrate': 160000,
                    'contentLength': '4000000',
                    'url': 'https://rr1.googlevideo.com/videoplayback?itag=251&c=VISIONOS',
                  },
                ],
              },
            }),
            200,
          );
        }
        if (urlStr.contains('googlevideo.com/videoplayback')) {
          return http.Response('ftypdash01234567', 206);
        }
        return http.Response('not found', 404);
      });

      final extractor = InnerTubePlayerExtractor(httpClient: mockClient);
      final service = StreamService(innerTube: extractor);
      try {
        expect(service.getCachedLoudnessDb('loud12345'), isNull);
        final sources = await service.resolveAudioSources('loud12345');
        expect(sources.first.loudnessDb, 4.25);
        expect(service.getCachedLoudnessDb('loud12345'), 4.25);
      } finally {
        service.dispose();
      }
    });
  });
}

class _FakeShuffleLocalStore extends LocalStore {
  final List<BlockedArtist> blocked;

  _FakeShuffleLocalStore({this.blocked = const <BlockedArtist>[]});

  @override
  Future<List<Track>> getFavorites() async => const <Track>[];

  @override
  Future<List<Track>> getRecentHistory({int limit = 30}) async => const <Track>[];

  @override
  Future<List<UserPlaylist>> getPlaylists() async => const <UserPlaylist>[];

  @override
  Future<List<FollowedArtist>> getFollowedArtists() async =>
      const <FollowedArtist>[];

  @override
  Future<List<BlockedArtist>> getBlockedArtists() async => blocked;

  @override
  Future<void> recordHistory(Track track) async {}

  @override
  Future<void> close() async {}
}

class _FakePrefetchStreamService extends StreamService {
  final List<String> prefetchedIds = <String>[];
  final Map<String, bool Function()> shouldContinueByVideoId =
      <String, bool Function()>{};

  @override
  Future<Uri> getProxyStreamUri(String videoId, {bool lowDataMode = false}) async =>
      Uri.parse('http://127.0.0.1:9999/stream?id=$videoId');

  @override
  String? getCachedQualityLabel(String videoId, {bool lowDataMode = false}) =>
      'OPUS 160k';

  @override
  Future<void> prefetchTrack(
    String videoId, {
    bool lowDataMode = false,
    bool Function()? shouldContinue,
  }) async {
    prefetchedIds.add(videoId);
    if (shouldContinue != null) {
      shouldContinueByVideoId[videoId] = shouldContinue;
    }
  }

  @override
  void dispose() {}
}

class _NoopAudioPlayer implements AudioPlayer {
  @override
  Future<Duration?> setAudioSource(
    AudioSource source, {
    bool preload = true,
    int? initialIndex,
    Duration? initialPosition,
  }) async =>
      const Duration(minutes: 3);

  @override
  Future<void> play() async {}

  @override
  Future<void> dispose() async {}

  @override
  Future<void> stop() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
