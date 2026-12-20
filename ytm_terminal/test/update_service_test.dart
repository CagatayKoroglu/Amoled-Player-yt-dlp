import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ytm_terminal/services/update_service.dart';

void main() {
  group('Version comparison', () {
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
  });

  group('APK download, header validation, SHA-256, and release checks', () {
    late HttpServer server;
    late Directory tempDir;

    final validApkBytes = Uint8List.fromList(<int>[
      0x50,
      0x4B,
      0x03,
      0x04,
      ...utf8.encode('fake-apk-zip-payload-for-ytm-terminal'),
    ]);
    late String validApkSha256;

    setUp(() async {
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
      expect(await File(savedPath).readAsBytes(), equals(validApkBytes));
      expect(progressEvents.last, equals(1.0));

      await service.installApk(savedPath);
      expect(installedPaths, equals([savedPath]));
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

      expect(tempDir.listSync(), isEmpty);
    });

    test('rejects non-APK HTML page (missing PK header) and deletes file', () async {
      final service = UpdateService(tempDirProvider: () async => tempDir);

      await expectLater(
        service.downloadApk('http://127.0.0.1:${server.port}/html-error.apk'),
        throwsA(isA<StateError>()),
      );

      expect(tempDir.listSync(), isEmpty);
    });

    test('rejects redirect downgrade to public plain HTTP URL', () async {
      final service = UpdateService(tempDirProvider: () async => tempDir);

      await expectLater(
        service.downloadFromDirectUrl(
          'http://127.0.0.1:${server.port}/redirect-to-public-http',
        ),
        throwsArgumentError,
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
  });
}
