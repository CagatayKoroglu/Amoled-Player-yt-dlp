import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:ytm_terminal/services/update_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  group('Version comparison', () {
    test('exposes v1.5.0+12 and default live GitHub repository', () {
      expect(UpdateService.appVersion, equals('1.5.0'));
      expect(UpdateService.appBuildNumber, equals(12));
      expect(UpdateService.appVersionFull, equals('1.5.0+12'));
      expect(
        UpdateService.defaultGithubRepo,
        equals('CagatayKoroglu/Amoled-Player-yt-dlp'),
      );
      expect(
        UpdateService.resolveGithubRepo(null),
        equals('CagatayKoroglu/Amoled-Player-yt-dlp'),
      );
      expect(
        UpdateService.resolveGithubRepo('   '),
        equals('CagatayKoroglu/Amoled-Player-yt-dlp'),
      );
      expect(
        UpdateService.resolveGithubRepo('  custom/fork  '),
        equals('custom/fork'),
      );
    });

    test('parses bool prefs and throttles automatic update checks (6h)', () {
      expect(UpdateService.parseBoolPref(null), isTrue);
      expect(UpdateService.parseBoolPref(''), isTrue);
      expect(UpdateService.parseBoolPref('true'), isTrue);
      expect(UpdateService.parseBoolPref('1'), isTrue);
      expect(UpdateService.parseBoolPref('false'), isFalse);
      expect(UpdateService.parseBoolPref('0'), isFalse);
      expect(
        UpdateService.parseBoolPref('garbage', defaultValue: false),
        isFalse,
      );

      final now = DateTime.utc(2026, 12, 22, 12, 0);
      expect(
        UpdateService.shouldAutoCheck(enabled: false, now: now),
        isFalse,
      );
      expect(
        UpdateService.shouldAutoCheck(enabled: true, lastCheckMsRaw: null, now: now),
        isTrue,
      );
      expect(
        UpdateService.shouldAutoCheck(enabled: true, lastCheckMsRaw: 'bad', now: now),
        isTrue,
      );

      final twoHoursAgo = now.subtract(const Duration(hours: 2));
      expect(
        UpdateService.shouldAutoCheck(
          enabled: true,
          lastCheckMsRaw: twoHoursAgo.millisecondsSinceEpoch.toString(),
          now: now,
        ),
        isFalse,
      );

      final exactSixHoursAgo = now.subtract(const Duration(hours: 6));
      expect(
        UpdateService.shouldAutoCheck(
          enabled: true,
          lastCheckMsRaw: exactSixHoursAgo.millisecondsSinceEpoch.toString(),
          now: now,
        ),
        isTrue,
      );

      final futureClockSkew = now.add(const Duration(minutes: 30));
      expect(
        UpdateService.shouldAutoCheck(
          enabled: true,
          lastCheckMsRaw: futureClockSkew.millisecondsSinceEpoch.toString(),
          now: now,
        ),
        isTrue,
      );
    });

    test('compares semver strings with optional v prefix', () {
      expect(UpdateService.compareVersions('v1.2.0', '1.1.0'), greaterThan(0));
      expect(UpdateService.isNewerVersion('v1.2.0', '1.1.0'), isTrue);
      expect(UpdateService.isNewerVersion('V2.0.0', '1.9.9'), isTrue);

      expect(UpdateService.compareVersions('1.1.0', 'v1.1.0'), equals(0));
      expect(UpdateService.isNewerVersion('1.1.0', '1.1.0'), isFalse);
      expect(UpdateService.isNewerVersion('1.0.9', '1.1.0'), isFalse);
      expect(UpdateService.compareVersions('1.1.0+3', '1.1.0'), equals(0));
    });

    test('handles pre-release tags according to SemVer precedence', () {
      // Pre-release of a newer minor version is newer than current stable.
      expect(UpdateService.isNewerVersion('1.2.0-rc.1', '1.1.0'), isTrue);
      // Pre-release of the same version is NOT newer than the stable release.
      expect(UpdateService.isNewerVersion('1.1.0-rc.1', '1.1.0'), isFalse);
      // Stable release IS newer than its own pre-release.
      expect(UpdateService.isNewerVersion('1.2.0', '1.2.0-rc.1'), isTrue);
      // Pre-release ordering: alpha < beta < rc, numeric segments compared numerically.
      expect(
        UpdateService.isNewerVersion('1.2.0-rc.1', '1.2.0-beta.2'),
        isTrue,
      );
      expect(
        UpdateService.isNewerVersion('1.2.0-beta.10', '1.2.0-beta.2'),
        isTrue,
      );
      expect(
        UpdateService.isNewerVersion('1.2.0-alpha.1', '1.2.0-beta.1'),
        isFalse,
      );
    });

    test('rejects non-numeric core semver segments instead of coercing to 0', () {
      expect(
        () => UpdateService.compareVersions('1.x.0', '1.0.0'),
        throwsFormatException,
      );
      expect(
        () => UpdateService.compareVersions('1..2', '1.0.2'),
        throwsFormatException,
      );
      expect(
        () => UpdateService.compareVersions('nightly', '1.0.0'),
        throwsFormatException,
      );
    });
  });

  group('ABI-specific APK selection', () {
    final splitAssets = <Map<String, dynamic>>[
      {
        'name': 'app-armeabi-v7a-release.apk',
        'browser_download_url':
            'https://example.com/app-armeabi-v7a-release.apk',
        'size': 21000000,
      },
      {
        'name': 'app-arm64-v8a-release.apk',
        'browser_download_url': 'https://example.com/app-arm64-v8a-release.apk',
        'size': 22000000,
      },
      {
        'name': 'app-x86_64-release.apk',
        'browser_download_url': 'https://example.com/app-x86_64-release.apk',
        'size': 24000000,
      },
      {
        'name': 'app-arm64-v8a-release.apk.sha256',
        'browser_download_url':
            'https://example.com/app-arm64-v8a-release.apk.sha256',
        'size': 96,
      },
    ];

    test('selects matching ABI for arm64-v8a, armeabi-v7a, and x86_64', () {
      expect(
        UpdateService.selectBestApkAsset(
          splitAssets,
          preferredAbi: 'arm64-v8a',
        )?['name'],
        equals('app-arm64-v8a-release.apk'),
      );
      expect(
        UpdateService.selectBestApkAsset(
          splitAssets,
          preferredAbi: 'armeabi-v7a',
        )?['name'],
        equals('app-armeabi-v7a-release.apk'),
      );
      expect(
        UpdateService.selectBestApkAsset(
          splitAssets,
          preferredAbi: 'x86_64',
        )?['name'],
        equals('app-x86_64-release.apk'),
      );
    });

    test('does not confuse x86 with x86_64', () {
      final x86Assets = <Map<String, dynamic>>[
        {
          'name': 'app-x86_64-release.apk',
          'browser_download_url': 'https://example.com/app-x86_64-release.apk',
        },
        {
          'name': 'app-x86-release.apk',
          'browser_download_url': 'https://example.com/app-x86-release.apk',
        },
      ];
      expect(
        UpdateService.selectBestApkAsset(
          x86Assets,
          preferredAbi: 'x86',
        )?['name'],
        equals('app-x86-release.apk'),
      );
    });

    test('falls back to arm64-v8a, then universal, then generic APK', () {
      expect(
        UpdateService.selectBestApkAsset(
          splitAssets,
          preferredAbi: 'riscv64',
        )?['name'],
        equals('app-arm64-v8a-release.apk'),
      );

      final universalFallbackAssets = <Map<String, dynamic>>[
        {
          'name': 'app-x86_64-release.apk',
          'browser_download_url': 'https://example.com/app-x86_64-release.apk',
        },
        {
          'name': 'app-universal-release.apk',
          'browser_download_url':
              'https://example.com/app-universal-release.apk',
        },
      ];
      expect(
        UpdateService.selectBestApkAsset(
          universalFallbackAssets,
          preferredAbi: 'arm64-v8a',
        )?['name'],
        equals('app-universal-release.apk'),
      );

      final genericAssets = <Map<String, dynamic>>[
        {
          'name': 'YTM_Terminal.exe',
          'browser_download_url': 'https://example.com/YTM_Terminal.exe',
        },
        {
          'name': 'app-release.apk',
          'browser_download_url': 'https://example.com/app-release.apk',
        },
      ];
      expect(
        UpdateService.selectBestApkAsset(
          genericAssets,
          preferredAbi: 'arm64-v8a',
        )?['name'],
        equals('app-release.apk'),
      );
    });
  });

  group('Direct URL security policy', () {
    test('allows HTTPS URLs and local LAN / loopback HTTP URLs', () {
      expect(
        UpdateService.isAllowedDownloadUrl(
          'https://github.com/user/repo/releases/download/v1.2.0/app.apk',
        ),
        isTrue,
      );
      expect(
        UpdateService.isAllowedDownloadUrl(
          'http://192.168.1.42:8080/app-arm64-v8a-release.apk',
        ),
        isTrue,
      );
      expect(
        UpdateService.isAllowedDownloadUrl('http://10.0.0.5/app.apk'),
        isTrue,
      );
      expect(
        UpdateService.isAllowedDownloadUrl('http://172.16.0.10/app.apk'),
        isTrue,
      );
      expect(
        UpdateService.isAllowedDownloadUrl('http://172.31.255.20/app.apk'),
        isTrue,
      );
      expect(
        UpdateService.isAllowedDownloadUrl('http://127.0.0.1:8080/app.apk'),
        isTrue,
      );
      expect(
        UpdateService.isAllowedDownloadUrl('http://localhost:8080/app.apk'),
        isTrue,
      );
    });

    test('rejects plain HTTP to public internet hosts and unsafe schemes', () {
      expect(
        UpdateService.isAllowedDownloadUrl('http://example.com/app.apk'),
        isFalse,
      );
      expect(
        UpdateService.isAllowedDownloadUrl('http://8.8.8.8/app.apk'),
        isFalse,
      );
      expect(
        UpdateService.isAllowedDownloadUrl('http://172.15.255.1/app.apk'),
        isFalse,
      );
      expect(
        UpdateService.isAllowedDownloadUrl('http://172.32.0.1/app.apk'),
        isFalse,
      );
      expect(
        UpdateService.isAllowedDownloadUrl('file:///sdcard/app.apk'),
        isFalse,
      );
      expect(
        UpdateService.isAllowedDownloadUrl('ftp://192.168.1.5/app.apk'),
        isFalse,
      );

      const service = UpdateService();
      expect(
        () => service.downloadFromDirectUrl('http://example.com/app.apk'),
        throwsArgumentError,
      );
    });

    test('forbids HTTPS to HTTP redirect downgrades even for loopback hosts', () {
      expect(
        () => UpdateService.validateRedirectTarget(
          Uri.parse('https://github.com/owner/repo/releases/download/v2/app.apk'),
          Uri.parse('http://127.0.0.1:8080/app.apk'),
        ),
        throwsA(isA<HttpException>()),
      );
      expect(
        () => UpdateService.validateRedirectTarget(
          Uri.parse('https://github.com/owner/repo/releases/download/v2/app.apk'),
          Uri.parse('http://192.168.1.10/app.apk'),
        ),
        throwsA(isA<HttpException>()),
      );
      expect(
        UpdateService.validateRedirectTarget(
          Uri.parse('https://github.com/owner/repo/releases/download/v2/app.apk'),
          Uri.parse('https://objects.githubusercontent.com/app.apk'),
        ),
        equals(Uri.parse('https://objects.githubusercontent.com/app.apk')),
      );
    });
  });

  group('Strict SHA-256 manifest parsing', () {
    final hashA = 'a' * 64;
    final hashB = 'b' * 64;

    test('matches exact basename with optional binary star and path prefix', () {
      final manifest = [
        '# SHA256 checksums',
        '$hashA  app-armeabi-v7a-release.apk',
        '$hashB *dist/app-arm64-v8a-release.apk',
      ].join('\n');

      expect(
        UpdateService.extractSha256FromText(
          manifest,
          assetName: 'app-armeabi-v7a-release.apk',
        ),
        equals(hashA),
      );
      expect(
        UpdateService.extractSha256FromText(
          manifest,
          assetName: 'app-arm64-v8a-release.apk',
        ),
        equals(hashB),
      );
    });

    test('rejects substring traps and does not fall back to first 64-hex token', () {
      final manifest = [
        '$hashA  app-arm64-v8a-release.apk.sha256',
        '$hashB  other-app.apk',
      ].join('\n');

      expect(
        UpdateService.extractSha256FromText(
          manifest,
          assetName: 'app-arm64-v8a-release.apk',
        ),
        isNull,
      );
      expect(
        UpdateService.extractSha256FromText(
          manifest,
          assetName: 'missing.apk',
        ),
        isNull,
      );
      expect(
        UpdateService.extractSha256FromText(
          hashA,
          assetName: 'app-arm64-v8a-release.apk',
        ),
        isNull,
      );
    });

    test('accepts a single bare 64-hex line only when assetName is omitted', () {
      expect(
        UpdateService.extractSha256FromText('  ${hashA.toUpperCase()}  \n'),
        equals(hashA),
      );
      expect(
        UpdateService.extractSha256FromText('$hashA\n$hashB\n'),
        isNull,
      );
    });
  });

  group('APK download, header validation, SHA-256, and release checks', () {
    late HttpServer server;
    late Directory tempDir;
    HttpOverrides? previousOverrides;

    final validApkBytes = Uint8List.fromList(<int>[
      0x50,
      0x4B,
      0x03,
      0x04,
      ...utf8.encode('fake-apk-zip-payload-for-ytm-terminal'),
    ]);
    late String validApkSha256;

    setUp(() async {
      previousOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      validApkSha256 = sha256.convert(validApkBytes).toString();
      tempDir = await Directory.systemTemp.createTemp('ytm_updater_test_');
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);

      server.listen((HttpRequest request) async {
        final path = request.uri.path;
        if (path == '/valid.apk') {
          request.response.statusCode = HttpStatus.ok;
          request.response.contentLength = validApkBytes.length;
          request.response.add(validApkBytes);
          await request.response.close();
          return;
        }
        if (path == '/valid.apk.sha256') {
          request.response.statusCode = HttpStatus.ok;
          request.response.write('$validApkSha256  app-arm64-v8a-release.apk\n');
          await request.response.close();
          return;
        }
        if (path == '/oversized.apk') {
          final socket = await request.response.detachSocket(
            writeHeaders: false,
          );
          socket.write(
            'HTTP/1.1 200 OK\r\n'
            'Content-Length: ${UpdateService.maxApkBytes + 1}\r\n'
            'Connection: close\r\n\r\n',
          );
          await socket.flush();
          await socket.close();
          return;
        }
        if (path == '/oversized.sha256') {
          request.response.statusCode = HttpStatus.ok;
          final padding = '0' * (UpdateService.maxChecksumBytes + 1024);
          request.response.write('$padding\n$validApkSha256  app-arm64-v8a-release.apk\n');
          await request.response.close();
          return;
        }
        if (path == '/release-oversized-sidecar') {
          final base = 'http://127.0.0.1:${server.port}';
          final payload = jsonEncode({
            'tag_name': 'v2.2.0',
            'body': 'Oversized checksum asset',
            'assets': [
              {
                'name': 'app-arm64-v8a-release.apk',
                'browser_download_url': '$base/valid.apk',
                'size': validApkBytes.length,
              },
              {
                'name': 'app-arm64-v8a-release.apk.sha256',
                'browser_download_url': '$base/oversized.sha256',
                'size': UpdateService.maxChecksumBytes + 2048,
              },
            ],
          });
          request.response.statusCode = HttpStatus.ok;
          request.response.write(payload);
          await request.response.close();
          return;
        }
        if (path == '/html-error.apk') {
          final html = utf8.encode('<html><body>Not an APK</body></html>');
          request.response.statusCode = HttpStatus.ok;
          request.response.contentLength = html.length;
          request.response.add(html);
          await request.response.close();
          return;
        }
        if (path == '/redirect-to-public-http') {
          request.response.statusCode = HttpStatus.found;
          request.response.headers.set(
            HttpHeaders.locationHeader,
            'http://example.com/downgraded.apk',
          );
          await request.response.close();
          return;
        }
        if (path == '/release-digest') {
          final base = 'http://127.0.0.1:${server.port}';
          final payload = jsonEncode({
            'tag_name': 'v2.0.0',
            'body': 'Improved updater & sync',
            'assets': [
              {
                'name': 'app-armeabi-v7a-release.apk',
                'browser_download_url': '$base/valid.apk',
                'size': validApkBytes.length,
                'digest': 'sha256:$validApkSha256',
              },
              {
                'name': 'app-arm64-v8a-release.apk',
                'browser_download_url': '$base/valid.apk',
                'size': validApkBytes.length,
                'digest': 'sha256:$validApkSha256',
              },
            ],
          });
          request.response.statusCode = HttpStatus.ok;
          request.response.write(payload);
          await request.response.close();
          return;
        }
        if (path == '/release-sidecar') {
          final base = 'http://127.0.0.1:${server.port}';
          final payload = jsonEncode({
            'tag_name': 'v2.1.0',
            'body': 'Sidecar checksum release',
            'assets': [
              {
                'name': 'app-arm64-v8a-release.apk',
                'browser_download_url': '$base/valid.apk',
                'size': validApkBytes.length,
              },
              {
                'name': 'app-arm64-v8a-release.apk.sha256',
                'browser_download_url': '$base/valid.apk.sha256',
                'size': 96,
              },
            ],
          });
          request.response.statusCode = HttpStatus.ok;
          request.response.write(payload);
          await request.response.close();
          return;
        }
        if (path == '/server-error') {
          request.response.statusCode = HttpStatus.internalServerError;
          request.response.write('boom');
          await request.response.close();
          return;
        }

        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
      });
    });

    tearDown(() async {
      HttpOverrides.global = previousOverrides;
      await server.close(force: true);
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    test('downloads valid PK/ZIP APK and passes SHA-256 verification', () async {
      final installedPaths = <String>[];
      final service = UpdateService(
        tempDirProvider: () async => tempDir,
        apkInstaller: (path) async => installedPaths.add(path),
      );
      final progressEvents = <double>[];

      final savedPath = await service.downloadFromDirectUrl(
        'http://127.0.0.1:${server.port}/valid.apk',
        expectedSha256: validApkSha256,
        onProgress: progressEvents.add,
      );

      expect(File(savedPath).existsSync(), isTrue);
      expect(
        p.basename(p.dirname(savedPath)),
        equals('updates'),
      );
      expect(
        p.isWithin(p.join(tempDir.path, 'updates'), savedPath),
        isTrue,
      );
      expect(await File(savedPath).readAsBytes(), equals(validApkBytes));
      expect(progressEvents.last, equals(1.0));

      await service.installApk(savedPath, expectedSha256: validApkSha256);
      expect(installedPaths, equals([savedPath]));
    });

    test('fails closed when SHA-256 is missing unless allowUnverified is true', () async {
      final service = UpdateService(tempDirProvider: () async => tempDir);

      await expectLater(
        service.downloadApk('http://127.0.0.1:${server.port}/valid.apk'),
        throwsA(isA<StateError>()),
      );
      await expectLater(
        service.downloadFromDirectUrl('http://127.0.0.1:${server.port}/valid.apk'),
        throwsA(isA<StateError>()),
      );

      final savedPath = await service.downloadFromDirectUrl(
        'http://127.0.0.1:${server.port}/valid.apk',
        allowUnverified: true,
      );
      expect(File(savedPath).existsSync(), isTrue);
    });

    test('rejects APK exceeding 250 MB cap', () async {
      final service = UpdateService(tempDirProvider: () async => tempDir);

      await expectLater(
        service.downloadApk(
          'http://127.0.0.1:${server.port}/oversized.apk',
          expectedSha256: validApkSha256,
        ),
        throwsA(isA<StateError>()),
      );
      expect(tempDir.listSync(recursive: true).whereType<File>(), isEmpty);
    });

    test('rejects SHA-256 mismatch and deletes corrupt file', () async {
      final service = UpdateService(tempDirProvider: () async => tempDir);
      final wrongHash = '0' * 64;

      await expectLater(
        service.downloadApk(
          'http://127.0.0.1:${server.port}/valid.apk',
          expectedSha256: wrongHash,
        ),
        throwsA(isA<StateError>()),
      );

      expect(tempDir.listSync(recursive: true).whereType<File>(), isEmpty);
    });

    test('rejects non-APK HTML page (missing PK header) and deletes file', () async {
      final service = UpdateService(tempDirProvider: () async => tempDir);

      await expectLater(
        service.downloadApk(
          'http://127.0.0.1:${server.port}/html-error.apk',
          allowUnverified: true,
        ),
        throwsA(isA<StateError>()),
      );

      expect(tempDir.listSync(recursive: true).whereType<File>(), isEmpty);
    });

    test('rejects redirect downgrade to public plain HTTP URL', () async {
      final service = UpdateService(tempDirProvider: () async => tempDir);

      await expectLater(
        service.downloadFromDirectUrl(
          'http://127.0.0.1:${server.port}/redirect-to-public-http',
          allowUnverified: true,
        ),
        throwsArgumentError,
      );
    });

    test('checkLatestRelease enforces strict owner/repo regex', () async {
      final service = UpdateService(
        releaseApiUriBuilder: (_) =>
            Uri.parse('http://127.0.0.1:${server.port}/release-digest'),
      );

      for (final badRepo in [
        'owner/repo?x=1',
        'owner/repo#frag',
        'owner/repo/extra',
        '../repo',
        'owner/..',
        'owner/repo with space',
        'only-one-segment',
      ]) {
        await expectLater(
          service.checkLatestRelease(badRepo),
          throwsArgumentError,
          reason: 'Should reject repo "$badRepo"',
        );
      }

      final info = await service.checkLatestRelease('my.owner_1/my-repo.2');
      expect(info.hasUpdate, isTrue);
    });

    test('checkLatestRelease ignores companion checksum exceeding 64 KB', () async {
      final service = UpdateService(
        releaseApiUriBuilder: (_) =>
            Uri.parse('http://127.0.0.1:${server.port}/release-oversized-sidecar'),
        abiProvider: () async => 'arm64-v8a',
      );

      final info = await service.checkLatestRelease('owner/repo');
      expect(info.hasUpdate, isTrue);
      expect(info.expectedSha256, isNull);
    });

    test('installApk forwards expectedSha256 to native method channel', () async {
      const channel = MethodChannel('com.ytmterminal/updater');
      MethodCall? capturedCall;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        capturedCall = call;
        return true;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
      });

      final apkFile = File(p.join(tempDir.path, 'updates', 'test.apk'));
      await apkFile.create(recursive: true);
      await apkFile.writeAsBytes(validApkBytes);

      const service = UpdateService();
      await service.installApk(
        apkFile.path,
        expectedSha256: 'SHA256:${validApkSha256.toUpperCase()}',
      );

      expect(capturedCall?.method, equals('installApk'));
      expect(
        capturedCall?.arguments,
        equals({
          'path': apkFile.path,
          'expectedSha256': validApkSha256,
        }),
      );
    });

    test('checkLatestRelease reads digest SHA-256, assetName, fileSizeBytes, and ABI', () async {
      final service = UpdateService(
        releaseApiUriBuilder: (_) =>
            Uri.parse('http://127.0.0.1:${server.port}/release-digest'),
        abiProvider: () async => 'armeabi-v7a',
      );

      final info = await service.checkLatestRelease('owner/repo');
      expect(info.hasUpdate, isTrue);
      expect(info.latestVersion, equals('2.0.0'));
      expect(info.assetName, equals('app-armeabi-v7a-release.apk'));
      expect(info.apkName, equals('app-armeabi-v7a-release.apk'));
      expect(info.fileSizeBytes, equals(validApkBytes.length));
      expect(info.expectedSha256, equals(validApkSha256));
    });

    test('checkLatestRelease falls back to companion .sha256 asset', () async {
      final service = UpdateService(
        releaseApiUriBuilder: (_) =>
            Uri.parse('http://127.0.0.1:${server.port}/release-sidecar'),
        abiProvider: () async => 'arm64-v8a',
      );

      final info = await service.checkLatestRelease('owner/repo');
      expect(info.hasUpdate, isTrue);
      expect(info.latestVersion, equals('2.1.0'));
      expect(info.expectedSha256, equals(validApkSha256));
    });

    test('checkSilently returns null on empty repo or API failure', () async {
      final service = UpdateService(
        releaseApiUriBuilder: (_) =>
            Uri.parse('http://127.0.0.1:${server.port}/server-error'),
      );

      expect(await service.checkSilently(''), isNull);
      expect(await service.checkSilently('owner/repo'), isNull);
    });

    test('downloadVerifiedUpdate stages APK, cleans stale files, and fails closed without SHA-256', () async {
      final service = UpdateService(tempDirProvider: () async => tempDir);

      final unverifiedInfo = UpdateInfo(
        hasUpdate: true,
        latestVersion: '2.3.0',
        downloadUrl: 'http://127.0.0.1:${server.port}/valid.apk',
        assetName: 'app-arm64-v8a-release.apk',
      );
      expect(UpdateService.hasValidSha256(unverifiedInfo), isFalse);
      await expectLater(
        service.downloadVerifiedUpdate(unverifiedInfo),
        throwsA(isA<StateError>()),
      );

      final updatesDir = Directory(p.join(tempDir.path, 'updates'));
      await updatesDir.create(recursive: true);
      final staleFile = File(p.join(updatesDir.path, 'old_1.0.0.apk'));
      await staleFile.writeAsBytes(validApkBytes);

      final verifiedInfo = UpdateInfo(
        hasUpdate: true,
        latestVersion: '2.3.0',
        downloadUrl: 'http://127.0.0.1:${server.port}/valid.apk',
        assetName: 'app-arm64-v8a-release.apk',
        expectedSha256: 'sha256:$validApkSha256',
      );
      expect(UpdateService.hasValidSha256(verifiedInfo), isTrue);

      final savedPath = await service.downloadVerifiedUpdate(verifiedInfo);
      expect(File(savedPath).existsSync(), isTrue);
      expect(staleFile.existsSync(), isFalse);
      expect(p.basename(p.dirname(savedPath)), equals('updates'));
      expect(savedPath.endsWith('app-arm64-v8a-release.apk'), isTrue);
    });

    test('getVerifiedCachedApkPath validates version, staging dir, PK bytes, and SHA-256', () async {
      final service = UpdateService(tempDirProvider: () async => tempDir);
      final latestInfo = UpdateInfo(
        hasUpdate: true,
        latestVersion: '2.4.0',
        downloadUrl: 'http://127.0.0.1:${server.port}/valid.apk',
        assetName: 'app-arm64-v8a-release.apk',
        expectedSha256: validApkSha256,
      );

      final updatesDir = Directory(p.join(tempDir.path, 'updates'));
      await updatesDir.create(recursive: true);
      final cachedFile = File(p.join(updatesDir.path, 'cached_2.4.0.apk'));
      await cachedFile.writeAsBytes(validApkBytes);

      // Valid cached APK matches version + SHA-256 + staging dir.
      expect(
        await service.getVerifiedCachedApkPath(
          filePath: cachedFile.path,
          cachedVersion: 'v2.4.0',
          cachedSha256: 'sha256:$validApkSha256',
          latestInfo: latestInfo,
        ),
        equals(cachedFile.path),
      );

      // Version mismatch rejected.
      expect(
        await service.getVerifiedCachedApkPath(
          filePath: cachedFile.path,
          cachedVersion: '2.3.9',
          cachedSha256: validApkSha256,
          latestInfo: latestInfo,
        ),
        isNull,
      );

      // File outside updates/ staging dir rejected.
      final outsideFile = File(p.join(tempDir.path, 'outside.apk'));
      await outsideFile.writeAsBytes(validApkBytes);
      expect(
        await service.getVerifiedCachedApkPath(
          filePath: outsideFile.path,
          cachedVersion: '2.4.0',
          cachedSha256: validApkSha256,
          latestInfo: latestInfo,
        ),
        isNull,
      );

      // Unverified release info (no SHA-256) rejected.
      final unverifiedLatest = UpdateInfo(
        hasUpdate: true,
        latestVersion: '2.4.0',
        downloadUrl: 'http://127.0.0.1:${server.port}/valid.apk',
      );
      expect(
        await service.getVerifiedCachedApkPath(
          filePath: cachedFile.path,
          cachedVersion: '2.4.0',
          cachedSha256: validApkSha256,
          latestInfo: unverifiedLatest,
        ),
        isNull,
      );

      // Tampered file bytes fail SHA-256 re-verification.
      await cachedFile.writeAsBytes(<int>[...validApkBytes, 0xFF]);
      expect(
        await service.getVerifiedCachedApkPath(
          filePath: cachedFile.path,
          cachedVersion: '2.4.0',
          cachedSha256: validApkSha256,
          latestInfo: latestInfo,
        ),
        isNull,
      );

      // Missing file rejected.
      await cachedFile.delete();
      expect(
        await service.getVerifiedCachedApkPath(
          filePath: cachedFile.path,
          cachedVersion: '2.4.0',
          cachedSha256: validApkSha256,
          latestInfo: latestInfo,
        ),
        isNull,
      );
    });
  });
}
