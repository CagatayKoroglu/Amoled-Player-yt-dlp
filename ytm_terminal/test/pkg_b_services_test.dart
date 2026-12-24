import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:ytm_terminal/services/audio_cache_service.dart';
import 'package:ytm_terminal/services/lyrics_service.dart';
import 'package:ytm_terminal/services/sponsorblock_service.dart';
import 'package:ytm_terminal/services/update_service.dart';

http.StreamedResponse _streamResponse(
  List<int> body, {
  int statusCode = 200,
  Map<String, String> headers = const {},
  int? contentLength,
}) {
  return http.StreamedResponse(
    Stream<List<int>>.value(body),
    statusCode,
    contentLength: contentLength,
    headers: headers,
  );
}

class _FakeHttpResponse extends Stream<List<int>> implements HttpClientResponse {
  @override
  final int statusCode;
  @override
  final int contentLength;
  @override
  final HttpHeaders headers;
  final Stream<List<int>> _stream;
  bool drained = false;

  _FakeHttpResponse({
    required this.statusCode,
    required Stream<List<int>> stream,
    this.contentLength = -1,
    Map<String, String> initialHeaders = const {},
  }) : _stream = stream,
       headers = _FakeHttpHeaders(initialHeaders);

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    return _stream.listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
  }

  @override
  Future<E> drain<E>([E? futureValue]) async {
    drained = true;
    await super.drain<void>();
    return futureValue as E;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeHttpHeaders implements HttpHeaders {
  final Map<String, List<String>> _values = {};

  _FakeHttpHeaders([Map<String, String> initial = const {}]) {
    initial.forEach((k, v) {
      _values[k.toLowerCase()] = [v];
    });
  }

  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {
    _values[name.toLowerCase()] = [value.toString()];
  }

  @override
  String? value(String name) {
    final list = _values[name.toLowerCase()];
    if (list == null || list.isEmpty) return null;
    return list.first;
  }

  @override
  List<String>? operator [](String name) => _values[name.toLowerCase()];

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeHttpClientRequest implements HttpClientRequest {
  @override
  final Uri uri;
  final Future<_FakeHttpResponse> Function(
    Uri uri,
    _FakeHttpClientRequest req,
  ) _handler;
  @override
  bool followRedirects = true;
  @override
  final HttpHeaders headers = _FakeHttpHeaders();

  _FakeHttpClientRequest(this.uri, this._handler);

  @override
  Future<HttpClientResponse> close() => _handler(uri, this);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeHttpClient implements HttpClient {
  final Future<_FakeHttpResponse> Function(
    Uri uri,
    _FakeHttpClientRequest req,
  ) _handler;
  @override
  bool autoUncompress = true;
  @override
  Duration? connectionTimeout;
  bool closed = false;

  _FakeHttpClient(this._handler);

  @override
  Future<HttpClientRequest> getUrl(Uri url) async {
    return _FakeHttpClientRequest(url, _handler);
  }

  @override
  void close({bool force = false}) {
    closed = true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  group('UpdateService version', () {
    test('bumped to 1.5.0+12', () {
      expect(UpdateService.appVersion, '1.5.0');
      expect(UpdateService.appBuildNumber, 12);
      expect(UpdateService.appVersionFull, '1.5.0+12');
    });
  });

  group('SponsorBlockService', () {
    test('parseSponsorBlockMode handles valid and invalid values', () {
      expect(parseSponsorBlockMode('off'), SponsorBlockMode.off);
      expect(parseSponsorBlockMode(' OFF '), SponsorBlockMode.off);
      expect(parseSponsorBlockMode('0'), SponsorBlockMode.off);
      expect(parseSponsorBlockMode('prompt'), SponsorBlockMode.prompt);
      expect(parseSponsorBlockMode('ask'), SponsorBlockMode.prompt);
      expect(parseSponsorBlockMode('auto'), SponsorBlockMode.auto);
      expect(parseSponsorBlockMode('skip'), SponsorBlockMode.auto);
      expect(parseSponsorBlockMode(null), SponsorBlockMode.prompt);
      expect(parseSponsorBlockMode('unknown'), SponsorBlockMode.prompt);
      expect(
        parseSponsorBlockMode('invalid', defaultValue: SponsorBlockMode.off),
        SponsorBlockMode.off,
      );
    });

    test('k-anonymity sends only 4-char SHA-256 prefix, never full videoId',
        () async {
      const videoId = 'dQw4w9WgXcQ';
      final expectedPrefix = sha256
          .convert(utf8.encode(videoId))
          .toString()
          .toLowerCase()
          .substring(0, 4);

      Uri? capturedUri;
      final client = MockClient.streaming((request, _) async {
        capturedUri = request.url;
        expect(request.followRedirects, isFalse);
        final payload = jsonEncode([
          {
            'videoID': 'OTHERVID999',
            'segments': [
              {
                'UUID': 'wrong-video-seg',
                'category': 'sponsor',
                'segment': [0, 30],
              },
            ],
          },
          {
            'videoID': videoId,
            'segments': [
              {
                'UUID': 'seg-1',
                'category': 'music_offtopic',
                'segment': [0.5, 12.25],
              },
            ],
          },
        ]);
        return _streamResponse(utf8.encode(payload));
      });

      final service = SponsorBlockService(httpClient: client);
      final segments = await service.fetchSegments(videoId);

      expect(capturedUri, isNotNull);
      expect(capturedUri!.scheme, 'https');
      expect(capturedUri!.host, 'api.sponsor.ajay.app');
      expect(capturedUri!.path, '/api/skipSegments/$expectedPrefix');
      expect(capturedUri!.toString().contains(videoId), isFalse);
      final cats =
          jsonDecode(capturedUri!.queryParameters['categories']!) as List;
      expect(cats, containsAll(['music_offtopic', 'sponsor']));

      expect(segments, hasLength(1));
      expect(segments.first.uuid, 'seg-1');
      expect(segments.first.category, 'music_offtopic');
      expect(segments.first.displayLabel, 'Müzik Dışı');
      expect(segments.first.start, const Duration(milliseconds: 500));
      expect(segments.first.end, const Duration(milliseconds: 12250));
      expect(segments.first.duration, const Duration(milliseconds: 11750));
      service.dispose();
    });

    test('filters invalid, negative, reversed, NaN, bool, and disallowed cats',
        () async {
      const videoId = 'FilterTest1';
      final client = MockClient.streaming((request, _) async {
        final payload = jsonEncode([
          {
            'videoID': videoId,
            'segments': [
              {'UUID': 'neg', 'category': 'sponsor', 'segment': [-1, 10]},
              {'UUID': 'rev', 'category': 'sponsor', 'segment': [20, 10]},
              {'UUID': 'eq', 'category': 'sponsor', 'segment': [10, 10]},
              {'UUID': 'huge', 'category': 'sponsor', 'segment': [1, 999999]},
              {'UUID': 'bool', 'category': 'sponsor', 'segment': [true, 10]},
              {'UUID': 'str', 'category': 'sponsor', 'segment': ['1', '10']},
              {'UUID': 'short', 'category': 'sponsor', 'segment': [1]},
              {'UUID': '', 'category': 'sponsor', 'segment': [1, 5]},
              {'UUID': 'bad\n', 'category': 'sponsor', 'segment': [1, 5]},
              {'UUID': 'other-cat', 'category': 'preview', 'segment': [1, 5]},
              {
                'UUID': 'valid-1',
                'category': 'sponsor',
                'segment': [3.0, 9.5],
              },
            ],
          },
          {
            // Case-sensitive videoID mismatch must be dropped.
            'videoID': videoId.toLowerCase(),
            'segments': [
              {'UUID': 'case-bad', 'category': 'sponsor', 'segment': [0, 5]},
            ],
          },
        ]);
        return _streamResponse(utf8.encode(payload));
      });

      final service = SponsorBlockService(httpClient: client);
      final segments = await service.fetchSegments(videoId);
      expect(segments.map((s) => s.uuid).toList(), ['valid-1']);
      expect(segments.first.displayLabel, 'Sponsor');
    });

    test('enforces 64 KB response cap (contentLength and streamed body)',
        () async {
      final oversized = List<int>.filled(
        SponsorBlockService.maxResponseBytes + 1,
        0x20,
      );

      final headerCapClient = MockClient.streaming(
        (_, __) async => _streamResponse(
          utf8.encode('[]'),
          contentLength: SponsorBlockService.maxResponseBytes + 1,
        ),
      );
      final streamCapClient = MockClient.streaming(
        (_, __) async => _streamResponse(oversized),
      );

      final s1 = SponsorBlockService(httpClient: headerCapClient);
      final s2 = SponsorBlockService(httpClient: streamCapClient);

      expect(await s1.fetchSegments('CapHeader01'), isEmpty);
      expect(await s2.fetchSegments('CapStream01'), isEmpty);
    });

    test('mergeSegments sorts, dedupes UUIDs, merges overlaps, caps at 20', () {
      final merged = SponsorBlockService.mergeSegments([
        const SkipSegment(
          uuid: 'c',
          category: 'sponsor',
          start: Duration(seconds: 30),
          end: Duration(seconds: 40),
        ),
        const SkipSegment(
          uuid: 'a',
          category: 'music_offtopic',
          start: Duration(seconds: 5),
          end: Duration(seconds: 15),
        ),
        const SkipSegment(
          uuid: 'a', // duplicate UUID
          category: 'music_offtopic',
          start: Duration(seconds: 5),
          end: Duration(seconds: 12),
        ),
        const SkipSegment(
          uuid: 'b', // overlaps 'a'
          category: 'sponsor',
          start: Duration(seconds: 10),
          end: Duration(seconds: 22),
        ),
        const SkipSegment(
          uuid: 'touch', // touches 'b'
          category: 'sponsor',
          start: Duration(seconds: 22),
          end: Duration(seconds: 25),
        ),
      ]);

      expect(merged, hasLength(2));
      expect(merged[0].uuid, 'a');
      expect(merged[0].start, const Duration(seconds: 5));
      expect(merged[0].end, const Duration(seconds: 25));
      expect(merged[1].uuid, 'c');

      final many = List.generate(
        30,
        (i) => SkipSegment(
          uuid: 'seg-$i',
          category: 'sponsor',
          start: Duration(seconds: i * 10),
          end: Duration(seconds: i * 10 + 2),
        ),
      );
      expect(
        SponsorBlockService.mergeSegments(many),
        hasLength(SponsorBlockService.maxSegmentsPerVideo),
      );
    });

    test('activeSegmentAt respects bounds and skippedUuids', () {
      final segments = [
        const SkipSegment(
          uuid: 's1',
          category: 'music_offtopic',
          start: Duration(seconds: 10),
          end: Duration(seconds: 20),
        ),
        const SkipSegment(
          uuid: 's2',
          category: 'sponsor',
          start: Duration(seconds: 25),
          end: Duration(seconds: 35),
        ),
      ];

      expect(
        SponsorBlockService.activeSegmentAt(
          segments,
          const Duration(milliseconds: 9999),
          const {},
        ),
        isNull,
      );
      expect(
        SponsorBlockService.activeSegmentAt(
          segments,
          const Duration(seconds: 10),
          const {},
        )?.uuid,
        's1',
      );
      expect(
        SponsorBlockService.activeSegmentAt(
          segments,
          const Duration(seconds: 15),
          const {'s1'},
        ),
        isNull,
      );
      expect(
        SponsorBlockService.activeSegmentAt(
          segments,
          const Duration(seconds: 20),
          const {},
        ),
        isNull,
      );
      expect(
        SponsorBlockService.activeSegmentAt(
          segments,
          const Duration(seconds: 30),
          const {'s1'},
        )?.uuid,
        's2',
      );
    });

    test('LRU cache enforces 50-entry bound and 1h TTL; 500 does not poison cache',
        () async {
      var now = DateTime(2026, 1, 1, 12, 0);
      var callCount = 0;
      var statusCode = 200;

      final client = MockClient.streaming((request, _) async {
        callCount++;
        if (statusCode != 200) {
          return _streamResponse(const [], statusCode: statusCode);
        }
        return _streamResponse(utf8.encode('[]'));
      });

      final service = SponsorBlockService(
        httpClient: client,
        nowProvider: () => now,
      );

      // Invalid videoId rejected without hitting network.
      expect(await service.fetchSegments('../bad'), isEmpty);
      expect(callCount, 0);

      // 500 fails open and does NOT cache.
      statusCode = 500;
      expect(await service.fetchSegments('FailOpen01'), isEmpty);
      expect(callCount, 1);
      statusCode = 200;
      expect(await service.fetchSegments('FailOpen01'), isEmpty);
      expect(callCount, 2);

      // Cached hit within 1h TTL.
      expect(await service.fetchSegments('FailOpen01'), isEmpty);
      expect(callCount, 2);

      // TTL expiry triggers refetch.
      now = now.add(const Duration(hours: 1));
      expect(await service.fetchSegments('FailOpen01'), isEmpty);
      expect(callCount, 3);

      // LRU eviction at 50 entries: fill v00..v49, touch v00, add v50 -> v01 evicted.
      service.clearCache();
      callCount = 0;
      for (var i = 0; i < 50; i++) {
        await service.fetchSegments('vid_${i.toString().padLeft(3, '0')}');
      }
      expect(callCount, 50);

      // Promote vid_000 (hit).
      await service.fetchSegments('vid_000');
      expect(callCount, 50);

      // Insert vid_050 (miss, evicts vid_001).
      await service.fetchSegments('vid_050');
      expect(callCount, 51);

      // vid_000 still cached (no fetch).
      await service.fetchSegments('vid_000');
      expect(callCount, 51);

      // vid_001 was evicted (must refetch).
      await service.fetchSegments('vid_001');
      expect(callCount, 52);
    });

    test('fails open on 302 redirect and network exception', () async {
      final redirectClient = MockClient.streaming(
        (_, __) async => _streamResponse(
          const [],
          statusCode: 302,
          headers: {'location': 'https://evil.example/'},
        ),
      );
      final errorClient = MockClient.streaming(
        (_, __) async => throw const SocketException('offline'),
      );

      expect(
        await SponsorBlockService(httpClient: redirectClient)
            .fetchSegments('Redirect01'),
        isEmpty,
      );
      expect(
        await SponsorBlockService(httpClient: errorClient)
            .fetchSegments('ErrorVid01'),
        isEmpty,
      );
    });
  });

  group('AudioCacheService', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('ytm_audio_cache_test_');
    });

    tearDown(() async {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    test('rejects invalid videoIds and path traversal attempts', () async {
      final cache = AudioCacheService(baseDirectory: tempDir);
      const badIds = [
        '../secret',
        '..\\secret',
        'abc/def',
        'abc\\def',
        'short',
        'a1234567890123456789012345678901234', // 35 chars
        'bad id!!',
        'bad\x00id12',
        'valid.webm',
      ];
      for (final id in badIds) {
        expect(AudioCacheService.isValidVideoId(id), isFalse, reason: id);
        expect(await cache.getCached(id), isNull, reason: id);
        expect(await cache.isCached(id), isFalse, reason: id);
        expect(await cache.remove(id), isFalse, reason: id);
        expect(
          await cache.cacheStreamFromUrl(
            id,
            Uri.parse('https://rr1.googlevideo.com/videoplayback'),
            mimeType: 'audio/webm',
          ),
          isNull,
          reason: id,
        );
      }
    });

    test('supports only .webm and .m4a MIME types', () {
      expect(AudioCacheService.extensionForMimeType('audio/webm'), '.webm');
      expect(
        AudioCacheService.extensionForMimeType('audio/webm; codecs="opus"'),
        '.webm',
      );
      expect(AudioCacheService.extensionForMimeType('audio/mp4'), '.m4a');
      expect(
        AudioCacheService.extensionForMimeType('audio/mp4; codecs="mp4a.40.2"'),
        '.m4a',
      );
      expect(AudioCacheService.extensionForMimeType('audio/m4a'), '.m4a');
      expect(AudioCacheService.extensionForMimeType('audio/x-m4a'), '.m4a');
      expect(AudioCacheService.extensionForMimeType('audio/mpeg'), isNull);
      expect(AudioCacheService.extensionForMimeType('text/html'), isNull);
    });

    test('isAllowedCacheUrl enforces HTTPS, public hosts, no control/userinfo',
        () {
      expect(
        AudioCacheService.isAllowedCacheUrl(
          Uri.parse('https://rr1---sn-test.googlevideo.com/videoplayback?id=1'),
        ),
        isTrue,
      );
      final rejected = [
        'http://rr1.googlevideo.com/videoplayback',
        'file:///etc/passwd',
        'ftp://example.com/a.webm',
        'https://localhost/audio.webm',
        'https://127.0.0.1/audio.webm',
        'https://10.0.0.5/audio.webm',
        'https://192.168.1.10/audio.webm',
        'https://172.16.5.4/audio.webm',
        'https://169.254.169.254/latest/meta-data',
        'https://0.0.0.0/audio.webm',
        'https://[::1]/audio.webm',
        'https://[fc00::1]/audio.webm',
        'https://[fe80::1]/audio.webm',
        'https://[::ffff:127.0.0.1]/audio.webm',
        'https://user:pass@example.com/audio.webm',
        'https://example.com:8443/audio.webm',
        'https://example.com/a%5Cb.webm',
      ];
      for (final raw in rejected) {
        expect(
          AudioCacheService.isAllowedCacheUrl(Uri.parse(raw)),
          isFalse,
          reason: raw,
        );
      }
      expect(
        AudioCacheService.isAllowedCacheUrl(
          Uri.parse('https://evil.example.com/a.webm'),
          urlValidator: (uri) => uri.host.endsWith('.googlevideo.com'),
        ),
        isFalse,
      );
      // Control character check.
      expect(
        AudioCacheService.isAllowedCacheUrl(
          Uri.parse('https://rr1.googlevideo.com/a?x=1%0A'),
          urlValidator: (uri) => !uri.toString().contains('%0A'),
        ),
        isFalse,
      );
    });

    test('atomic write, orphan .part cleanup, offline hit, remove, and clear',
        () async {
      final orphan = File(p.join(tempDir.path, 'stale123.abcdef.part'));
      await orphan.writeAsBytes([1, 2, 3, 4]);
      final nonAudio = File(p.join(tempDir.path, 'readme.txt'));
      await nonAudio.writeAsString('ignore me');

      final payload = Uint8List.fromList(List.generate(2048, (i) => i % 251));
      final progressEvents = <double>[];
      String? seenUserAgent;

      final cache = AudioCacheService(
        baseDirectory: tempDir,
        httpClientFactory: () => _FakeHttpClient((uri, req) async {
          seenUserAgent = req.headers.value(HttpHeaders.userAgentHeader);
          return _FakeHttpResponse(
            statusCode: 200,
            contentLength: payload.length,
            stream: Stream<List<int>>.fromIterable([
              payload.sublist(0, 1024),
              payload.sublist(1024),
            ]),
          );
        }),
      );

      await cache.init();
      expect(await orphan.exists(), isFalse);

      final entry = await cache.cacheStreamFromUrl(
        'Track000001',
        Uri.parse('https://rr1.googlevideo.com/videoplayback'),
        mimeType: 'audio/webm; codecs="opus"',
        userAgent: 'TestUA/1.0',
        onProgress: progressEvents.add,
      );

      expect(entry, isNotNull);
      expect(seenUserAgent, 'TestUA/1.0');
      expect(entry!.bytes, payload.length);
      expect(entry.mimeType, 'audio/webm');
      expect(p.extension(entry.file.path), '.webm');
      expect(await entry.file.readAsBytes(), payload);
      expect(progressEvents.last, 1.0);

      // No .part files remain.
      final partFiles = tempDir
          .listSync()
          .where((e) => e.path.endsWith('.part'))
          .toList();
      expect(partFiles, isEmpty);

      expect(await cache.isCached('Track000001'), isTrue);
      expect(await cache.getTotalBytes(), payload.length);
      expect(await cache.getEntryCount(), 1);

      final hit = await cache.getCached('Track000001');
      expect(hit, isNotNull);
      expect(hit!.bytes, payload.length);

      // Re-caching as m4a removes sibling .webm file.
      final m4aEntry = await cache.cacheStreamFromUrl(
        'Track000001',
        Uri.parse('https://rr1.googlevideo.com/videoplayback'),
        mimeType: 'audio/mp4',
      );
      expect(m4aEntry, isNotNull);
      expect(p.extension(m4aEntry!.file.path), '.m4a');
      expect(await cache.getEntryCount(), 1);
      expect(await File(p.join(tempDir.path, 'Track000001.webm')).exists(),
          isFalse);

      expect(await cache.remove('Track000001'), isTrue);
      expect(await cache.getEntryCount(), 0);
      expect(await cache.getTotalBytes(), 0);

      // Clear deletes cached files and keeps unrelated files untouched.
      await cache.cacheStreamFromUrl(
        'Track000002',
        Uri.parse('https://rr1.googlevideo.com/videoplayback'),
        mimeType: 'audio/webm',
      );
      await cache.clear();
      expect(await cache.getEntryCount(), 0);
      expect(await nonAudio.exists(), isTrue);
    });

    test('failed mid-stream download leaves no .part or final file', () async {
      final cache = AudioCacheService(
        baseDirectory: tempDir,
        httpClientFactory: () => _FakeHttpClient((uri, req) async {
          final controller = StreamController<List<int>>();
          controller.add([1, 2, 3, 4]);
          controller.addError(const SocketException('dropped'));
          unawaited(controller.close());
          return _FakeHttpResponse(
            statusCode: 200,
            contentLength: 100,
            stream: controller.stream,
          );
        }),
      );

      final result = await cache.cacheStreamFromUrl(
        'DropTrack01',
        Uri.parse('https://rr1.googlevideo.com/videoplayback'),
        mimeType: 'audio/webm',
      );
      expect(result, isNull);
      expect(tempDir.listSync(), isEmpty);
    });

    test('maxBytes=0 disables caching without making HTTP calls', () async {
      var hits = 0;
      final cache = AudioCacheService(
        baseDirectory: tempDir,
        maxBytes: 0,
        httpClientFactory: () => _FakeHttpClient((uri, req) async {
          hits++;
          return _FakeHttpResponse(
            statusCode: 200,
            stream: Stream<List<int>>.value([1, 2, 3]),
          );
        }),
      );

      expect(
        await cache.cacheStreamFromUrl(
          'Disabled001',
          Uri.parse('https://rr1.googlevideo.com/videoplayback'),
          mimeType: 'audio/webm',
        ),
        isNull,
      );
      expect(hits, 0);
      expect(await cache.getCached('Disabled001'), isNull);
    });

    test('LRU eviction evicts least-recently-accessed entry first', () async {
      final cache = AudioCacheService(
        baseDirectory: tempDir,
        maxBytes: 2500,
      );

      Future<File> seed(String id, int size, DateTime mtime) async {
        final f = File(p.join(tempDir.path, '$id.webm'));
        await f.writeAsBytes(Uint8List(size));
        await f.setLastModified(mtime);
        return f;
      }

      await seed('TrackA00001', 1000, DateTime(2026, 1, 1, 10, 0, 0));
      await seed('TrackB00001', 1000, DateTime(2026, 1, 1, 10, 1, 0));
      await seed('TrackC00001', 1000, DateTime(2026, 1, 1, 10, 2, 0));

      // Touch TrackA so TrackB becomes the oldest (LRU).
      expect(await cache.getCached('TrackA00001'), isNotNull);

      await cache.evictToFit(2000);
      expect(await cache.isCached('TrackA00001'), isTrue);
      expect(await cache.isCached('TrackC00001'), isTrue);
      expect(await cache.isCached('TrackB00001'), isFalse);
      expect(await cache.getTotalBytes(), 2000);

      // Setting maxBytes to 0 wipes everything.
      await cache.setMaxBytes(0);
      expect(await cache.getEntryCount(), 0);
    });

    test('enforces 60 MiB single-file cap (header and streamed)', () async {
      const cap = AudioCacheService.maxSingleFileBytes;
      final oneMb = Uint8List(1024 * 1024);

      final headerCache = AudioCacheService(
        baseDirectory: tempDir,
        maxBytes: 1024 * 1024 * 1024,
        httpClientFactory: () => _FakeHttpClient((uri, req) async {
          return _FakeHttpResponse(
            statusCode: 200,
            contentLength: cap + 1,
            stream: Stream<List<int>>.value([1, 2, 3]),
          );
        }),
      );
      expect(
        await headerCache.cacheStreamFromUrl(
          'BigHdr00001',
          Uri.parse('https://rr1.googlevideo.com/videoplayback'),
          mimeType: 'audio/webm',
        ),
        isNull,
      );

      final streamCache = AudioCacheService(
        baseDirectory: tempDir,
        maxBytes: 1024 * 1024 * 1024,
        httpClientFactory: () => _FakeHttpClient((uri, req) async {
          return _FakeHttpResponse(
            statusCode: 200,
            contentLength: -1,
            stream: Stream<List<int>>.fromIterable(
              List.generate(61, (_) => oneMb),
            ),
          );
        }),
      );
      expect(
        await streamCache.cacheStreamFromUrl(
          'BigStr00001',
          Uri.parse('https://rr1.googlevideo.com/videoplayback'),
          mimeType: 'audio/webm',
        ),
        isNull,
      );
      expect(tempDir.listSync(), isEmpty);
    });

    test('manual redirect validation enforces HTTPS, host check, and 3-hop cap',
        () async {
      // Valid 1-hop HTTPS redirect.
      var hop = 0;
      final okCache = AudioCacheService(
        baseDirectory: tempDir,
        httpClientFactory: () => _FakeHttpClient((uri, req) async {
          expect(req.followRedirects, isFalse);
          hop++;
          if (hop == 1) {
            return _FakeHttpResponse(
              statusCode: 302,
              stream: const Stream.empty(),
              initialHeaders: {
                'location': 'https://rr2.googlevideo.com/final.webm',
              },
            );
          }
          return _FakeHttpResponse(
            statusCode: 200,
            contentLength: 4,
            stream: Stream<List<int>>.value([9, 8, 7, 6]),
          );
        }),
      );
      final ok = await okCache.cacheStreamFromUrl(
        'RedirOk0001',
        Uri.parse('https://rr1.googlevideo.com/start'),
        mimeType: 'audio/webm',
        urlValidator: (u) => u.host.endsWith('.googlevideo.com'),
      );
      expect(ok, isNotNull);
      expect(hop, 2);

      // Rejected redirect to HTTP, private IP, and disallowed host.
      for (final target in [
        'http://rr2.googlevideo.com/insecure',
        'https://127.0.0.1/local',
        'https://evil.example.org/bad',
      ]) {
        final badCache = AudioCacheService(
          baseDirectory: tempDir,
          httpClientFactory: () => _FakeHttpClient((uri, req) async {
            return _FakeHttpResponse(
              statusCode: 302,
              stream: const Stream.empty(),
              initialHeaders: {'location': target},
            );
          }),
        );
        expect(
          await badCache.cacheStreamFromUrl(
            'RedirBad001',
            Uri.parse('https://rr1.googlevideo.com/start'),
            mimeType: 'audio/webm',
            urlValidator: (u) => u.host.endsWith('.googlevideo.com'),
          ),
          isNull,
          reason: target,
        );
      }

      // 4-hop redirect loop rejected (> maxRedirects = 3).
      var loopCount = 0;
      final loopCache = AudioCacheService(
        baseDirectory: tempDir,
        httpClientFactory: () => _FakeHttpClient((uri, req) async {
          loopCount++;
          return _FakeHttpResponse(
            statusCode: 302,
            stream: const Stream.empty(),
            initialHeaders: {
              'location': 'https://rr$loopCount.googlevideo.com/next',
            },
          );
        }),
      );
      expect(
        await loopCache.cacheStreamFromUrl(
          'RedirLoop01',
          Uri.parse('https://rr0.googlevideo.com/start'),
          mimeType: 'audio/webm',
        ),
        isNull,
      );
      expect(loopCount, AudioCacheService.maxRedirects + 1);
    });
  });

  group('LyricsService', () {
    test('parseLrc handles mm:ss, .xx, .xxx, multi-tags, metadata, malformed',
        () {
      const raw = '''
[ar:Daft Punk]
[ti:One More Time]
[offset:+500]
[by:tester]
[00:10.00][01:20.50]Chorus line
[00:05.125]Millis line
[00:02]No fraction line
[00:07.5]Single digit frac
[00:99.00]Invalid seconds
[00:12unclosed line
plain garbage without tag
[00:15.00]   
[00:10.00]Second equal time
''';
      final lines = LyricsService.parseLrc(raw);
      expect(lines, hasLength(6));
      expect(lines[0], const LyricLine(time: Duration(seconds: 2), text: 'No fraction line'));
      expect(
        lines[1],
        const LyricLine(
          time: Duration(seconds: 5, milliseconds: 125),
          text: 'Millis line',
        ),
      );
      expect(
        lines[2],
        const LyricLine(
          time: Duration(seconds: 7, milliseconds: 500),
          text: 'Single digit frac',
        ),
      );
      // Stable sort preserves order on equal timestamp.
      expect(lines[3], const LyricLine(time: Duration(seconds: 10), text: 'Chorus line'));
      expect(lines[4], const LyricLine(time: Duration(seconds: 10), text: 'Second equal time'));
      expect(
        lines[5],
        const LyricLine(
          time: Duration(minutes: 1, seconds: 20, milliseconds: 500),
          text: 'Chorus line',
        ),
      );
    });

    test('activeLineIndex uses binary search accurately including -1', () {
      expect(LyricsService.activeLineIndex(const [], Duration.zero), -1);

      final lines = List.generate(
        1000,
        (i) => LyricLine(
          time: Duration(seconds: (i + 1) * 2),
          text: 'Line $i',
        ),
      );
      expect(LyricsService.activeLineIndex(lines, const Duration(seconds: 1)), -1);
      expect(LyricsService.activeLineIndex(lines, const Duration(seconds: 2)), 0);
      expect(
        LyricsService.activeLineIndex(lines, const Duration(seconds: 3, milliseconds: 999)),
        0,
      );
      expect(LyricsService.activeLineIndex(lines, const Duration(seconds: 1000)), 499);
      expect(LyricsService.activeLineIndex(lines, const Duration(seconds: 9999)), 999);
    });

    test('LyricsResult isSynced and isEmpty', () {
      const empty = LyricsResult(
        trackTitle: 'T',
        artistName: 'A',
        plainLyrics: '   ',
      );
      expect(empty.isEmpty, isTrue);
      expect(empty.isSynced, isFalse);

      const plain = LyricsResult(
        trackTitle: 'T',
        artistName: 'A',
        plainLyrics: 'hello world',
      );
      expect(plain.isEmpty, isFalse);
      expect(plain.isSynced, isFalse);
    });

    test('fetchLyrics hits /api/get first and caches result', () async {
      final calls = <Uri>[];
      final client = MockClient.streaming((request, _) async {
        calls.add(request.url);
        expect(request.url.scheme, 'https');
        expect(request.url.host, 'lrclib.net');
        expect(request.url.path, '/api/get');
        return _streamResponse(
          utf8.encode(
            jsonEncode({
              'trackName': 'Instant Crush',
              'artistName': 'Daft Punk',
              'syncedLyrics': '[00:10.00]I did not want to be the one',
              'plainLyrics': 'I did not want to be the one',
            }),
          ),
        );
      });

      final service = LyricsService(httpClient: client);
      final r1 = await service.fetchLyrics(
        title: 'Instant Crush',
        artist: 'Daft Punk',
        duration: const Duration(seconds: 337),
      );
      final r2 = await service.fetchLyrics(
        title: 'Instant Crush',
        artist: 'Daft Punk',
        duration: const Duration(seconds: 337),
      );

      expect(calls, hasLength(1));
      expect(calls.first.queryParameters['duration'], '337');
      expect(r1, isNotNull);
      expect(r1!.isSynced, isTrue);
      expect(r1.syncedLines.first.text, 'I did not want to be the one');
      expect(r2, same(r1));
    });

    test('fetchLyrics falls back to /api/search matching closest ±4s duration',
        () async {
      final calls = <Uri>[];
      final client = MockClient.streaming((request, _) async {
        calls.add(request.url);
        if (request.url.path == '/api/get') {
          return _streamResponse(const [], statusCode: 404);
        }
        return _streamResponse(
          utf8.encode(
            jsonEncode([
              {
                'trackName': 'Too Far',
                'artistName': 'Artist',
                'duration': 210, // +10s outside ±4s
                'syncedLyrics': '[00:01.00]Wrong duration',
              },
              {
                'trackName': 'Plain Closer',
                'artistName': 'Artist',
                'duration': 200, // exact, but plain only
                'plainLyrics': 'Just plain text',
              },
              {
                'trackName': 'Synced Within Tol',
                'artistName': 'Artist',
                'duration': 203, // +3s within ±4s, synced wins!
                'syncedLyrics': '[00:05.00]Synced match',
              },
            ]),
          ),
        );
      });

      final service = LyricsService(httpClient: client);
      final result = await service.fetchLyrics(
        title: 'Song',
        artist: 'Artist',
        duration: const Duration(seconds: 200),
      );
      expect(calls.map((u) => u.path).toList(), ['/api/get', '/api/search']);
      expect(result, isNotNull);
      expect(result!.trackTitle, 'Synced Within Tol');
      expect(result.isSynced, isTrue);
    });

    test('fetchLyrics enforces 512 KB cap and caches genuine misses only',
        () async {
      final oversized = List<int>.filled(
        LyricsService.maxResponseBytes + 1,
        0x20,
      );
      final capClient = MockClient.streaming(
        (_, __) async => _streamResponse(oversized),
      );
      expect(
        await LyricsService(httpClient: capClient).fetchLyrics(
          title: 'Big',
          artist: 'Artist',
        ),
        isNull,
      );

      var hits = 0;
      var status = 404;
      final missClient = MockClient.streaming((request, _) async {
        hits++;
        return _streamResponse(const [], statusCode: status);
      });
      final missService = LyricsService(httpClient: missClient);

      // Genuine 404 on both /api/get and /api/search caches null.
      expect(await missService.fetchLyrics(title: 'Nope', artist: 'A'), isNull);
      expect(hits, 2);
      expect(await missService.fetchLyrics(title: 'Nope', artist: 'A'), isNull);
      expect(hits, 2);

      // 500 does not cache.
      status = 500;
      expect(await missService.fetchLyrics(title: 'Err', artist: 'A'), isNull);
      expect(hits, 3);
      status = 404;
      expect(await missService.fetchLyrics(title: 'Err', artist: 'A'), isNull);
      expect(hits, 5);
    });

    test('fetchLyrics LRU cache evicts oldest after 30 entries', () async {
      var hits = 0;
      final client = MockClient.streaming((request, _) async {
        hits++;
        final title = request.url.queryParameters['track_name'] ?? '';
        return _streamResponse(
          utf8.encode(
            jsonEncode({
              'trackName': title,
              'artistName': 'Artist',
              'plainLyrics': 'Lyrics for $title',
            }),
          ),
        );
      });

      final service = LyricsService(httpClient: client);
      for (var i = 0; i < 30; i++) {
        await service.fetchLyrics(title: 'T$i', artist: 'Artist');
      }
      expect(hits, 30);

      // Promote T0.
      await service.fetchLyrics(title: 'T0', artist: 'Artist');
      expect(hits, 30);

      // Add T30 -> evicts T1.
      await service.fetchLyrics(title: 'T30', artist: 'Artist');
      expect(hits, 31);

      // T0 still cached.
      await service.fetchLyrics(title: 'T0', artist: 'Artist');
      expect(hits, 31);

      // T1 evicted -> refetch.
      await service.fetchLyrics(title: 'T1', artist: 'Artist');
      expect(hits, 32);
    });
  });
}
