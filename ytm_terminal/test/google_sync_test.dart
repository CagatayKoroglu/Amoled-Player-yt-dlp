import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:ytm_terminal/services/google_sync_service.dart';

void main() {
  group('PKCE (RFC 7636) & Least-Privilege Scope', () {
    test('generateCodeVerifier produces RFC 7636 URL-safe CSPRNG verifier', () {
      final v1 = GoogleSyncService.generateCodeVerifier();
      final v2 = GoogleSyncService.generateCodeVerifier();

      expect(v1.length, inInclusiveRange(43, 128));
      expect(v1, matches(RegExp(r'^[A-Za-z0-9\-._~]+$')));
      expect(v1, isNot(equals(v2)));
    });

    test('deriveCodeChallenge matches RFC 7636 Appendix B test vector', () {
      const rfcVerifier = 'dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk';
      const expectedChallenge = 'E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM';

      expect(
        GoogleSyncService.deriveCodeChallenge(rfcVerifier),
        equals(expectedChallenge),
      );
    });

    test('buildAuthorizationUri requests ONLY drive.appdata scope with S256 PKCE', () {
      final uri = GoogleSyncService.buildAuthorizationUri(
        clientId: 'test-client.apps.googleusercontent.com',
        redirectUri: 'http://127.0.0.1:45678/oauth2callback',
        codeChallenge: 'E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM',
        state: 'csrf_state_123',
      );

      expect(uri.scheme, 'https');
      expect(uri.host, 'accounts.google.com');
      expect(uri.queryParameters['scope'], GoogleSyncService.scopeAppData);
      expect(
        uri.queryParameters['scope']!.split(RegExp(r'\s+')),
        equals(['https://www.googleapis.com/auth/drive.appdata']),
      );
      expect(uri.queryParameters['code_challenge_method'], 'S256');
      expect(uri.queryParameters['response_type'], 'code');
      expect(uri.queryParameters['state'], 'csrf_state_123');
      expect(uri.queryParameters['access_type'], 'offline');
    });
  });

  group('Envelope Integrity, E2E Encryption & Python Cross-Platform Vector', () {
    final samplePayload = <String, dynamic>{
      'playlists': [
        {
          'tracks': [
            {
              'videoId': 'v1',
              'title': 'Uyan',
              'artist': 'Mor ve Ötesi',
              'durationSeconds': 215,
              'sourceType': 'SONG',
            },
          ],
          'name': 'Gece',
        },
      ],
      'favorites': [
        {
          'artist': 'Duman',
          'title': 'Senden Daha Güzel',
          'videoId': 'v2',
          'durationSeconds': 240,
          'sourceType': 'SONG',
        },
      ],
      'followedArtists': [
        {'name': 'Mor ve Ötesi', 'artistId': 'UC123'},
      ],
    };

    test('matches exact Python cross-platform vector (canonical JSON, SHA-256, E2E ciphertext & MAC)', () {
      const expectedCanon =
          '{"favorites":[{"artist":"Duman","durationSeconds":240,"sourceType":"SONG","title":"Senden Daha Güzel","videoId":"v2"}],'
          '"followedArtists":[{"artistId":"UC123","name":"Mor ve Ötesi"}],'
          '"playlists":[{"name":"Gece","tracks":[{"artist":"Mor ve Ötesi","durationSeconds":215,"sourceType":"SONG","title":"Uyan","videoId":"v1"}]}]}';
      const expectedPlainSha =
          '3af45429d90bc9e7319ba00afa4f25f1e3d55915bc75e1ffc8e8c2a9dba1a876';
      const expectedCiphertext =
          'B6dOubwx9/xsxlC8wmbbnJH+7w8kmexNuEzMeOWzmrnS9TsdAXUBL9tnT+AVDCSHHEb9k83JKMDiBmhb4k5D0pDPWBbp/jGauK6UZxjMab7kdpMqXYg+jUIVNLlkuJZC3k31DyKdUFc0TKrYJc04d9cVogRduZVxJW4fMTDatc5IMVkG+BdF8nokWceMPyKX45nZ14VjqvG57IgH35KUBWzscDq26B+7NOnqk3/tufWwUf846vDfitTuzIB5J/exXKfIQbfwcr/C6AARcTjWOjdvQvdRt6cyJn55/wAr7g9xduFw4Vbl4hA+DYLekBDUtWmxQqhsT00+zI918Rlg5fPNVsrUNeCnXDBXNBnBTJ6f1ONH2T1ehGm5wZrssH08yAp/Q58vJ2DNSAeJRy6q2lBhg7wDQK4uhRCYrzlfzt1uhHzs';
      const expectedMac = 'y4otVth2lgboTB7hm/PArlvmT7cYj57ViRkM2veOx6w=';

      expect(GoogleSyncService.canonicalJson(samplePayload), expectedCanon);

      final plainEnv = GoogleSyncService.wrapPayload(samplePayload);
      expect(plainEnv['encrypted'], isFalse);
      expect(plainEnv['schema'], GoogleSyncService.schemaVersion);
      expect(plainEnv['sha256'], expectedPlainSha);
      expect(GoogleSyncService.unwrapPayload(plainEnv), equals(samplePayload));

      final salt = Uint8List.fromList(List<int>.generate(16, (i) => i));
      final nonce = Uint8List.fromList(List<int>.generate(16, (i) => i + 16));
      final encEnv = GoogleSyncService.wrapPayload(
        samplePayload,
        passphrase: 'ÇokGüçlüParola!2026',
        saltOverride: salt,
        nonceOverride: nonce,
        iterations: 2000,
      );

      expect(encEnv['encrypted'], isTrue);
      expect(encEnv['ciphertext'], expectedCiphertext);
      expect(encEnv['mac'], expectedMac);

      final unwrapped = GoogleSyncService.unwrapPayload(
        encEnv,
        passphrase: 'ÇokGüçlüParola!2026',
      );
      expect(unwrapped, equals(samplePayload));
    });

    test('rejects tampered unencrypted payload, wrong passphrase, missing passphrase, and tampered MAC', () {
      final plainEnv = GoogleSyncService.wrapPayload(samplePayload);
      final tamperedPlain = Map<String, dynamic>.from(plainEnv);
      tamperedPlain['payload'] = {'favorites': []};
      expect(
        () => GoogleSyncService.unwrapPayload(tamperedPlain),
        throwsStateError,
      );

      final encEnv = GoogleSyncService.wrapPayload(
        samplePayload,
        passphrase: 'secret-pass',
        iterations: 2000,
      );

      expect(
        () => GoogleSyncService.unwrapPayload(encEnv, passphrase: null),
        throwsStateError,
      );
      expect(
        () => GoogleSyncService.unwrapPayload(encEnv, passphrase: 'wrong-pass'),
        throwsStateError,
      );

      final tamperedCt = Map<String, dynamic>.from(encEnv);
      final rawCt = base64Decode(encEnv['ciphertext'] as String);
      rawCt[0] ^= 0xff;
      tamperedCt['ciphertext'] = base64Encode(rawCt);
      expect(
        () => GoogleSyncService.unwrapPayload(tamperedCt, passphrase: 'secret-pass'),
        throwsStateError,
      );
    });

    test('rejects encrypted:false downgrade when local E2E passphrase is set', () {
      final plainEnv = GoogleSyncService.wrapPayload(samplePayload);
      expect(
        () => GoogleSyncService.unwrapPayload(
          plainEnv,
          passphrase: 'active-e2e-passphrase',
        ),
        throwsStateError,
      );
    });

    test('rejects oversized ciphertext base64 in unwrapPayload', () {
      final oversized = <String, dynamic>{
        'schema': GoogleSyncService.schemaVersion,
        'encrypted': true,
        'alg': GoogleSyncService.cipherAlgorithm,
        'iterations': 2000,
        'salt': base64Encode(List<int>.filled(16, 1)),
        'nonce': base64Encode(List<int>.filled(16, 2)),
        'ciphertext': 'A' * (GoogleSyncService.maxCiphertextBase64Length + 4),
        'mac': base64Encode(List<int>.filled(32, 3)),
      };
      expect(
        () => GoogleSyncService.unwrapPayload(oversized, passphrase: 'pw'),
        throwsFormatException,
      );
    });
  });

  group('OAuth Loopback, Token Refresh, Drive appDataFolder Sync & Revoke', () {
    test('connectWithGoogle enforces state CSRF check and exchanges PKCE code', () async {
      final vault = InMemorySecureVault();
      String? capturedVerifier;
      String? capturedCode;

      final mockHttp = MockClient((request) async {
        if (request.url.toString() == 'https://oauth2.googleapis.com/token') {
          capturedVerifier = request.bodyFields['code_verifier'];
          capturedCode = request.bodyFields['code'];
          return http.Response(
            jsonEncode({
              'access_token': 'acc_initial_123',
              'refresh_token': 'ref_secret_456',
              'expires_in': 3600,
              'scope': GoogleSyncService.scopeAppData,
            }),
            200,
          );
        }
        if (request.url.host == 'www.googleapis.com' &&
            request.url.path == '/drive/v3/about') {
          expect(request.headers['Authorization'], 'Bearer acc_initial_123');
          return http.Response.bytes(
            utf8.encode(
              jsonEncode({
                'user': {
                  'emailAddress': 'guvenli.kullanici@gmail.com',
                  'displayName': 'Güvenli Kullanıcı',
                },
              }),
            ),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }
        return http.Response('not found', 404);
      });

      final service = GoogleSyncService(
        vault: vault,
        httpClient: mockHttp,
        launchBrowser: (authUri) async {
          expect(authUri.queryParameters['scope'], GoogleSyncService.scopeAppData);
          final redirectUri = Uri.parse(authUri.queryParameters['redirect_uri']!);
          final state = authUri.queryParameters['state']!;
          final callback = redirectUri.replace(
            queryParameters: {'code': 'auth_code_xyz', 'state': state},
          );
          final client = HttpClient();
          try {
            final req = await client.getUrl(callback);
            final resp = await req.close();
            expect(resp.statusCode, 200);
            await resp.drain<void>();
          } finally {
            client.close(force: true);
          }
        },
      );

      final status = await service.connectWithGoogle(
        clientId: 'my-client-id.apps.googleusercontent.com',
        passphrase: 'e2e-password',
      );

      expect(status.isConnected, isTrue);
      expect(status.accountEmail, 'guvenli.kullanici@gmail.com');
      expect(status.hasPassphrase, isTrue);
      expect(capturedCode, 'auth_code_xyz');
      expect(capturedVerifier, isNotNull);
      expect(capturedVerifier!.length, inInclusiveRange(43, 128));
    });

    test('connectWithGoogle rejects mismatched CSRF state without aborting valid callback and sends CSP + GET check', () async {
      final vault = InMemorySecureVault();
      final mockHttp = MockClient((request) async {
        if (request.url.toString() == 'https://oauth2.googleapis.com/token') {
          return http.Response(
            jsonEncode({
              'access_token': 'acc_valid',
              'refresh_token': 'ref_valid',
              'expires_in': 3600,
              'scope': GoogleSyncService.scopeAppData,
            }),
            200,
          );
        }
        return http.Response('{}', 200);
      });

      final service = GoogleSyncService(
        vault: vault,
        httpClient: mockHttp,
        oauthTimeout: const Duration(seconds: 2),
        launchBrowser: (authUri) async {
          final redirectUri = Uri.parse(authUri.queryParameters['redirect_uri']!);
          final state = authUri.queryParameters['state']!;
          final client = HttpClient();
          try {
            // Non-GET must return 405 without aborting.
            final postReq = await client.postUrl(redirectUri);
            final postResp = await postReq.close();
            expect(postResp.statusCode, HttpStatus.methodNotAllowed);
            await postResp.drain<void>();

            // Bad state returns 400 with CSP header and keeps listening.
            final badCallback = redirectUri.replace(
              queryParameters: {'code': 'evil_code', 'state': 'wrong_csrf_state'},
            );
            final badReq = await client.getUrl(badCallback);
            final badResp = await badReq.close();
            expect(badResp.statusCode, HttpStatus.badRequest);
            expect(
              badResp.headers.value('content-security-policy'),
              "default-src 'none'; style-src 'unsafe-inline'",
            );
            await badResp.drain<void>();

            // Subsequent valid callback succeeds.
            final goodCallback = redirectUri.replace(
              queryParameters: {'code': 'good_code', 'state': state},
            );
            final goodReq = await client.getUrl(goodCallback);
            final goodResp = await goodReq.close();
            expect(goodResp.statusCode, HttpStatus.ok);
            await goodResp.drain<void>();
          } finally {
            client.close(force: true);
          }
        },
      );

      final status = await service.connectWithGoogle(
        clientId: 'my-client-id.apps.googleusercontent.com',
      );
      expect(status.isConnected, isTrue);
    });

    test('connectWithGoogle escapes HTML in OAuth error message and rejects empty scope', () async {
      final vault = InMemorySecureVault();
      String? errorHtmlBody;
      final mockHttp = MockClient((_) async => http.Response('{}', 200));

      final service = GoogleSyncService(
        vault: vault,
        httpClient: mockHttp,
        oauthTimeout: const Duration(seconds: 2),
        launchBrowser: (authUri) async {
          final redirectUri = Uri.parse(authUri.queryParameters['redirect_uri']!);
          final state = authUri.queryParameters['state']!;
          final errCallback = redirectUri.replace(
            queryParameters: {
              'error': '<script>alert(1)</script>',
              'state': state,
            },
          );
          final client = HttpClient();
          try {
            final req = await client.getUrl(errCallback);
            final resp = await req.close();
            errorHtmlBody = await utf8.decodeStream(resp);
          } finally {
            client.close(force: true);
          }
        },
      );

      await expectLater(
        () => service.connectWithGoogle(
          clientId: 'my-client-id.apps.googleusercontent.com',
        ),
        throwsStateError,
      );
      expect(errorHtmlBody, isNotNull);
      expect(errorHtmlBody, isNot(contains('<script>')));

      // Empty granted scope must be rejected.
      final emptyScopeHttp = MockClient((request) async {
        if (request.url.toString() == 'https://oauth2.googleapis.com/token') {
          return http.Response(
            jsonEncode({
              'access_token': 'acc_empty_scope',
              'expires_in': 3600,
              'scope': '',
            }),
            200,
          );
        }
        return http.Response('{}', 200);
      });
      final emptyScopeSvc = GoogleSyncService(
        vault: InMemorySecureVault(),
        httpClient: emptyScopeHttp,
        oauthTimeout: const Duration(seconds: 2),
        launchBrowser: (authUri) async {
          final redirectUri = Uri.parse(authUri.queryParameters['redirect_uri']!);
          final state = authUri.queryParameters['state']!;
          final client = HttpClient();
          try {
            final req = await client.getUrl(
              redirectUri.replace(queryParameters: {'code': 'ok', 'state': state}),
            );
            final resp = await req.close();
            await resp.drain<void>();
          } finally {
            client.close(force: true);
          }
        },
      );
      await expectLater(
        () => emptyScopeSvc.connectWithGoogle(
          clientId: 'my-client-id.apps.googleusercontent.com',
        ),
        throwsStateError,
      );
    });

    test('connectWithGoogle times out when only invalid CSRF state arrives', () async {
      final vault = InMemorySecureVault();
      final mockHttp = MockClient((_) async => http.Response('{}', 200));

      final service = GoogleSyncService(
        vault: vault,
        httpClient: mockHttp,
        oauthTimeout: const Duration(milliseconds: 250),
        launchBrowser: (authUri) async {
          final redirectUri = Uri.parse(authUri.queryParameters['redirect_uri']!);
          final badCallback = redirectUri.replace(
            queryParameters: {'code': 'evil_code', 'state': 'wrong_csrf_state'},
          );
          final client = HttpClient();
          try {
            final req = await client.getUrl(badCallback);
            final resp = await req.close();
            expect(resp.statusCode, 400);
            await resp.drain<void>();
          } finally {
            client.close(force: true);
          }
        },
      );

      await expectLater(
        () => service.connectWithGoogle(
          clientId: 'my-client-id.apps.googleusercontent.com',
        ),
        throwsA(isA<TimeoutException>()),
      );
      expect((await service.getStatus()).isConnected, isFalse);
    });

    test('syncPayload refreshes expired token, downloads/merges/uploads in appDataFolder, and disconnectAndRevoke revokes + wipes vault', () async {
      final vault = InMemorySecureVault();
      await vault.write('google_client_id', 'cid-123');
      await vault.write('google_access_token', 'expired_token');
      await vault.write('google_refresh_token', 'refresh_tok_999');
      await vault.write('google_token_expiry_ms', '1000'); // expired
      await vault.write('google_account_email', 'user@example.com');
      await vault.write('google_sync_passphrase', 'sync-pass-42');

      final remotePayload = <String, dynamic>{
        'favorites': [
          {
            'videoId': 'remote1',
            'title': 'Remote Track',
            'artist': 'Remote Artist',
            'durationSeconds': 180,
            'sourceType': 'SONG',
          },
        ],
        'followedArtists': <dynamic>[],
        'playlists': <dynamic>[],
      };
      final remoteEnvelope = GoogleSyncService.wrapPayload(
        remotePayload,
        passphrase: 'sync-pass-42',
        iterations: 2000,
      );

      var refreshed = false;
      String? uploadedBody;
      String? revokedToken;

      final mockHttp = MockClient((request) async {
        final url = request.url.toString();
        if (url == 'https://oauth2.googleapis.com/token' &&
            request.bodyFields['grant_type'] == 'refresh_token') {
          refreshed = true;
          expect(request.bodyFields['refresh_token'], 'refresh_tok_999');
          return http.Response(
            jsonEncode({
              'access_token': 'fresh_access_tok',
              'expires_in': 3600,
            }),
            200,
          );
        }
        if (request.url.path == '/drive/v3/files' && request.method == 'GET') {
          expect(request.headers['Authorization'], 'Bearer fresh_access_tok');
          expect(request.url.queryParameters['spaces'], 'appDataFolder');
          return http.Response(
            jsonEncode({
              'files': [
                {'id': 'file_abc_123', 'name': GoogleSyncService.syncFileName},
              ],
            }),
            200,
          );
        }
        if (request.url.path == '/drive/v3/files/file_abc_123' &&
            request.url.queryParameters['alt'] == 'media') {
          return http.Response(jsonEncode(remoteEnvelope), 200);
        }
        if (request.url.path == '/upload/drive/v3/files/file_abc_123' &&
            request.method == 'PATCH') {
          uploadedBody = request.body;
          return http.Response(jsonEncode({'id': 'file_abc_123'}), 200);
        }
        if (url == 'https://oauth2.googleapis.com/revoke' &&
            request.method == 'POST') {
          revokedToken = request.bodyFields['token'];
          return http.Response('', 200);
        }
        return http.Response('unexpected: ${request.method} $url', 404);
      });

      final service = GoogleSyncService(vault: vault, httpClient: mockHttp);

      final localPayload = <String, dynamic>{
        'favorites': [
          {
            'videoId': 'local1',
            'title': 'Local Track',
            'artist': 'Local Artist',
            'durationSeconds': 200,
            'sourceType': 'SONG',
          },
        ],
        'followedArtists': <dynamic>[],
        'playlists': <dynamic>[],
      };

      final result = await service.syncPayload(
        localPayload,
        mergeFn: (local, remote) {
          final mergedFavs = <dynamic>[
            ...(local['favorites'] as List? ?? const []),
            ...(remote['favorites'] as List? ?? const []),
          ];
          return {
            'favorites': mergedFavs,
            'followedArtists': const <dynamic>[],
            'playlists': const <dynamic>[],
          };
        },
      );

      expect(refreshed, isTrue);
      expect((result.mergedPayload['favorites'] as List).length, 2);
      expect(result.accountEmail, 'user@example.com');
      expect(uploadedBody, isNotNull);

      final uploadedEnvelope = jsonDecode(uploadedBody!) as Map<String, dynamic>;
      expect(uploadedEnvelope['encrypted'], isTrue);
      final decryptedBack = GoogleSyncService.unwrapPayload(
        uploadedEnvelope,
        passphrase: 'sync-pass-42',
      );
      expect((decryptedBack['favorites'] as List).length, 2);

      // Disconnect & revoke
      await service.disconnectAndRevoke();
      expect(revokedToken, 'refresh_tok_999');
      expect(vault.debugSnapshot(), isEmpty);
      expect((await service.getStatus()).isConnected, isFalse);
    });

    test('syncPayload creates new file inside appDataFolder when none exists yet', () async {
      final vault = InMemorySecureVault();
      await vault.write('google_client_id', 'cid-new');
      await vault.write('google_access_token', 'valid_tok');
      await vault.write(
        'google_token_expiry_ms',
        (DateTime.now().millisecondsSinceEpoch + 3600000).toString(),
      );

      String? multipartBody;
      final mockHttp = MockClient((request) async {
        if (request.url.path == '/drive/v3/files' && request.method == 'GET') {
          expect(request.url.queryParameters['spaces'], 'appDataFolder');
          return http.Response(jsonEncode({'files': <dynamic>[]}), 200);
        }
        if (request.url.path == '/upload/drive/v3/files' &&
            request.method == 'POST') {
          expect(request.url.queryParameters['uploadType'], 'multipart');
          multipartBody = request.body;
          return http.Response(jsonEncode({'id': 'new_file_id_777'}), 200);
        }
        return http.Response('unexpected', 404);
      });

      final service = GoogleSyncService(vault: vault, httpClient: mockHttp);
      final local = <String, dynamic>{
        'favorites': [
          {
            'videoId': 'trk1',
            'title': 'Uyan',
            'artist': 'Mor ve Ötesi',
            'durationSeconds': 215,
            'sourceType': 'SONG',
          },
        ],
        'followedArtists': <dynamic>[],
        'playlists': <dynamic>[],
      };

      final res = await service.syncPayload(
        local,
        mergeFn: (l, r) => l,
      );

      expect(multipartBody, isNotNull);
      expect(multipartBody, contains('"parents":["appDataFolder"]'));
      expect(multipartBody, contains(GoogleSyncService.syncFileName));
      expect(await vault.read('google_drive_file_id'), 'new_file_id_777');
      expect((res.mergedPayload['favorites'] as List).length, 1);
    });
  });
}
