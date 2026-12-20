import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

class GoogleSyncStatus {
  final bool isConnected;
  final String? accountEmail;
  final String? clientId;
  final bool hasClientSecret;
  final bool hasPassphrase;
  final DateTime? lastSyncedAt;

  const GoogleSyncStatus({
    required this.isConnected,
    this.accountEmail,
    this.clientId,
    this.hasClientSecret = false,
    this.hasPassphrase = false,
    this.lastSyncedAt,
  });
}

class GoogleSyncResult {
  final Map<String, dynamic> mergedPayload;
  final String summary;
  final String? accountEmail;
  final DateTime syncedAt;

  const GoogleSyncResult({
    required this.mergedPayload,
    required this.summary,
    this.accountEmail,
    required this.syncedAt,
  });
}

abstract class SecureVault {
  Future<void> write(String key, String value);
  Future<String?> read(String key);
  Future<void> delete(String key);
  Future<void> clearAll();
}

/// Hardware-backed Android Keystore AES-256-GCM vault via platform channel.
class AndroidSecureVault implements SecureVault {
  static const MethodChannel _channel = MethodChannel('com.ytmterminal/security');

  const AndroidSecureVault();

  @override
  Future<void> write(String key, String value) async {
    await _channel.invokeMethod<bool>('writeSecret', {
      'key': key,
      'value': value,
    });
  }

  @override
  Future<String?> read(String key) async {
    return _channel.invokeMethod<String>('readSecret', {'key': key});
  }

  @override
  Future<void> delete(String key) async {
    await _channel.invokeMethod<bool>('deleteSecret', {'key': key});
  }

  @override
  Future<void> clearAll() async {
    await _channel.invokeMethod<bool>('clearAllSecrets');
  }
}

/// In-memory vault fallback for unit tests and non-Android desktop environments.
class InMemorySecureVault implements SecureVault {
  final Map<String, String> _store = <String, String>{};

  @override
  Future<void> write(String key, String value) async {
    _store[key] = value;
  }

  @override
  Future<String?> read(String key) async {
    return _store[key];
  }

  @override
  Future<void> delete(String key) async {
    _store.remove(key);
  }

  @override
  Future<void> clearAll() async {
    _store.clear();
  }

  Map<String, String> debugSnapshot() => Map<String, String>.unmodifiable(_store);
}

class GoogleSyncService {
  /// Strictly least-privilege Google Drive hidden application data scope ONLY.
  /// Cannot see, list, read, or modify any user Drive files, Gmail, Photos, or YouTube.
  static const String scopeAppData =
      'https://www.googleapis.com/auth/drive.appdata';
  static const String syncFileName = 'ytm_terminal_sync_v1.json';
  static const String schemaVersion = 'ytm_terminal_sync_v1';
  static const String cipherAlgorithm =
      'PBKDF2-HMAC-SHA256+HMAC-SHA256-CTR+HMAC-SHA256';
  static const int defaultPbkdf2Iterations = 100000;
  static const int maxEnvelopeBytes = 10 * 1024 * 1024;
  static const int maxApiResponseBytes = 2 * 1024 * 1024;
  static const int maxCiphertextBase64Length = (maxEnvelopeBytes * 4) ~/ 3 + 1024;
  static const String githubTokenKey = 'github_token';

  static final RegExp _driveFileIdRegex = RegExp(r'^[A-Za-z0-9_-]{1,256}$');
  static final RegExp _unsafeBrowserUrlChars =
      RegExp(r'''[\s"'<>\\`|\x00-\x1f\x7f]''');
  static final RegExp _oauthErrorCodeRegex = RegExp(r'^[A-Za-z0-9_.-]{1,64}$');
  static const HtmlEscape _htmlEscape = HtmlEscape();

  static const String _authEndpoint =
      'https://accounts.google.com/o/oauth2/v2/auth';
  static const String _tokenEndpoint = 'https://oauth2.googleapis.com/token';
  static const String _revokeEndpoint = 'https://oauth2.googleapis.com/revoke';
  static const String _driveFilesEndpoint =
      'https://www.googleapis.com/drive/v3/files';
  static const String _driveUploadEndpoint =
      'https://www.googleapis.com/upload/drive/v3/files';
  static const String _driveAboutEndpoint =
      'https://www.googleapis.com/drive/v3/about';

  static const String _kClientId = 'google_client_id';
  static const String _kClientSecret = 'google_client_secret';
  static const String _kPassphrase = 'google_sync_passphrase';
  static const String _kAccessToken = 'google_access_token';
  static const String _kRefreshToken = 'google_refresh_token';
  static const String _kTokenExpiryMs = 'google_token_expiry_ms';
  static const String _kAccountEmail = 'google_account_email';
  static const String _kDriveFileId = 'google_drive_file_id';
  static const String _kLastSyncedMs = 'google_last_synced_ms';

  static const MethodChannel _securityChannel =
      MethodChannel('com.ytmterminal/security');

  final SecureVault _vault;
  final http.Client _httpClient;
  final bool _ownsHttpClient;
  final Future<void> Function(Uri url) _launchBrowser;
  final Duration _oauthTimeout;

  GoogleSyncService({
    SecureVault? vault,
    http.Client? httpClient,
    Future<void> Function(Uri url)? launchBrowser,
    Duration oauthTimeout = const Duration(seconds: 180),
  })  : _vault = vault ?? _defaultVault(),
        _httpClient = httpClient ?? http.Client(),
        _ownsHttpClient = httpClient == null,
        _launchBrowser = launchBrowser ?? _defaultLaunchBrowser,
        _oauthTimeout = oauthTimeout;

  SecureVault get vault => _vault;

  static SecureVault _defaultVault() {
    if (Platform.isAndroid) {
      return const AndroidSecureVault();
    }
    return InMemorySecureVault();
  }

  static Future<void> _defaultLaunchBrowser(Uri url) async {
    final rawUrl = url.toString();
    if (url.scheme.toLowerCase() != 'https' ||
        url.host.isEmpty ||
        url.userInfo.isNotEmpty ||
        _unsafeBrowserUrlChars.hasMatch(rawUrl)) {
      throw ArgumentError('Yalnızca geçerli ve güvenli https:// adresleri açılabilir.');
    }
    if (Platform.isAndroid) {
      await _securityChannel.invokeMethod<bool>('openExternalUrl', {
        'url': rawUrl,
      });
      return;
    }
    if (Platform.isWindows) {
      await Process.run(
        'rundll32',
        ['url.dll,FileProtocolHandler', rawUrl],
      );
      return;
    }
    if (Platform.isMacOS) {
      await Process.run('open', [rawUrl]);
      return;
    }
    await Process.run('xdg-open', [rawUrl]);
  }

  void dispose() {
    if (_ownsHttpClient) {
      _httpClient.close();
    }
  }

  Future<GoogleSyncStatus> getStatus() async {
    final accessToken = await _vault.read(_kAccessToken);
    final refreshToken = await _vault.read(_kRefreshToken);
    final clientId = await _vault.read(_kClientId);
    final clientSecret = await _vault.read(_kClientSecret);
    final passphrase = await _vault.read(_kPassphrase);
    final email = await _vault.read(_kAccountEmail);
    final lastSyncedRaw = await _vault.read(_kLastSyncedMs);

    DateTime? lastSyncedAt;
    if (lastSyncedRaw != null && lastSyncedRaw.isNotEmpty) {
      final ms = int.tryParse(lastSyncedRaw);
      if (ms != null) {
        lastSyncedAt = DateTime.fromMillisecondsSinceEpoch(ms);
      }
    }

    final isConnected = (refreshToken != null && refreshToken.isNotEmpty) ||
        (accessToken != null && accessToken.isNotEmpty);

    return GoogleSyncStatus(
      isConnected: isConnected,
      accountEmail: (email != null && email.isNotEmpty) ? email : null,
      clientId: (clientId != null && clientId.isNotEmpty) ? clientId : null,
      hasClientSecret: clientSecret != null && clientSecret.isNotEmpty,
      hasPassphrase: passphrase != null && passphrase.isNotEmpty,
      lastSyncedAt: lastSyncedAt,
    );
  }

  Future<void> saveOAuthConfig({
    required String clientId,
    String? clientSecret,
    String? passphrase,
  }) async {
    final cleanId = clientId.trim();
    if (cleanId.isEmpty || RegExp(r'\s').hasMatch(cleanId)) {
      throw ArgumentError('Geçerli bir Google OAuth Client ID girin.');
    }
    await _vault.write(_kClientId, cleanId);

    if (clientSecret != null) {
      final cleanSecret = clientSecret.trim();
      if (cleanSecret.isEmpty) {
        await _vault.delete(_kClientSecret);
      } else {
        await _vault.write(_kClientSecret, cleanSecret);
      }
    }

    if (passphrase != null) {
      if (passphrase.isEmpty) {
        await _vault.delete(_kPassphrase);
      } else {
        await _vault.write(_kPassphrase, passphrase);
      }
    }
  }

  Future<GoogleSyncStatus> connectWithGoogle({
    required String clientId,
    String? clientSecret,
    String? passphrase,
  }) async {
    await saveOAuthConfig(
      clientId: clientId,
      clientSecret: clientSecret,
      passphrase: passphrase,
    );

    final cleanClientId = clientId.trim();
    final effectiveSecret = await _vault.read(_kClientSecret);

    final codeVerifier = generateCodeVerifier();
    final codeChallenge = deriveCodeChallenge(codeVerifier);
    final state = _generateRandomBase64Url(32);

    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final redirectUri = 'http://127.0.0.1:${server.port}/oauth2callback';
    final authUri = buildAuthorizationUri(
      clientId: cleanClientId,
      redirectUri: redirectUri,
      codeChallenge: codeChallenge,
      state: state,
    );

    final codeCompleter = Completer<String>();

    final sub = server.listen((HttpRequest request) async {
      try {
        if (request.method != 'GET') {
          request.response.statusCode = HttpStatus.methodNotAllowed;
          request.response.headers.set('Allow', 'GET');
          request.response.headers.set('Cache-Control', 'no-store');
          request.response.headers.set('X-Content-Type-Options', 'nosniff');
          await request.response.close();
          return;
        }
        if (request.uri.path != '/oauth2callback') {
          request.response.statusCode = HttpStatus.notFound;
          await request.response.close();
          return;
        }
        if (codeCompleter.isCompleted) {
          request.response.statusCode = HttpStatus.gone;
          await request.response.close();
          return;
        }

        final params = request.uri.queryParameters;
        final returnedState = params['state'] ?? '';
        if (returnedState.isEmpty ||
            !_constantTimeEquals(utf8.encode(returnedState), utf8.encode(state))) {
          _writeHtmlResponse(
            request.response,
            HttpStatus.badRequest,
            'Güvenlik Doğrulaması Başarısız',
            'OAuth güvenlik anahtarı (state) eşleşmedi. Bu pencereyi kapatıp tekrar deneyin.',
          );
          await request.response.close();
          // Keep listening so a stray/local probe cannot abort an in-flight OAuth login.
          return;
        }

        final rawError = params['error'];
        if (rawError != null && rawError.isNotEmpty) {
          final safeError = _oauthErrorCodeRegex.hasMatch(rawError)
              ? rawError
              : 'access_denied';
          _writeHtmlResponse(
            request.response,
            HttpStatus.ok,
            'Bağlantı İptal Edildi',
            'Google yetkilendirmesi iptal edildi ($safeError). Uygulamaya dönebilirsiniz.',
          );
          await request.response.close();
          codeCompleter.completeError(
            StateError('Google yetkilendirmesi iptal edildi: $safeError'),
          );
          return;
        }

        final code = params['code'] ?? '';
        if (code.isEmpty) {
          _writeHtmlResponse(
            request.response,
            HttpStatus.badRequest,
            'Yetkilendirme Kodu Eksik',
            'Google yanıtında yetkilendirme kodu bulunamadı.',
          );
          await request.response.close();
          codeCompleter.completeError(
            StateError('Google yetkilendirme kodu alınamadı.'),
          );
          return;
        }

        _writeHtmlResponse(
          request.response,
          HttpStatus.ok,
          'Bağlantı Başarılı',
          'Google hesabınız güvenli biçimde (yalnızca gizli uygulama alanı) bağlandı. '
              'Bu sekmeyi kapatıp YTM Terminal uygulamasına dönebilirsiniz.',
        );
        await request.response.close();
        codeCompleter.complete(code);
      } catch (e) {
        if (!codeCompleter.isCompleted) {
          codeCompleter.completeError(e);
        }
      }
    });

    final authCodeFuture = codeCompleter.future.timeout(
      _oauthTimeout,
      onTimeout: () => throw TimeoutException(
        'Google girişi zaman aşımına uğradı (${_oauthTimeout.inSeconds} sn).',
      ),
    );
    // Attach a no-op error handler immediately so an early callback error
    // arriving before _launchBrowser finishes never escapes as an unhandled
    // zone error before `await authCodeFuture` observes it.
    unawaited(authCodeFuture.then<void>((_) {}, onError: (_) {}));

    String authCode;
    try {
      await _launchBrowser(authUri);
      authCode = await authCodeFuture;
    } finally {
      await sub.cancel();
      await server.close(force: true);
    }

    final tokenBody = <String, String>{
      'client_id': cleanClientId,
      'code': authCode,
      'code_verifier': codeVerifier,
      'redirect_uri': redirectUri,
      'grant_type': 'authorization_code',
    };
    if (effectiveSecret != null && effectiveSecret.isNotEmpty) {
      tokenBody['client_secret'] = effectiveSecret;
    }

    final tokenResp = await _httpClient
        .post(
          Uri.parse(_tokenEndpoint),
          headers: const {'Content-Type': 'application/x-www-form-urlencoded'},
          body: tokenBody,
        )
        .timeout(const Duration(seconds: 20));

    if (tokenResp.statusCode < 200 || tokenResp.statusCode >= 300) {
      throw StateError(
        'Google token alımı başarısız (${tokenResp.statusCode}): ${_extractGoogleError(_decodeUtf8(tokenResp))}',
      );
    }

    final tokenData = _parseJsonMap(_decodeUtf8(tokenResp));
    final accessToken = (tokenData['access_token'] as String?)?.trim() ?? '';
    final refreshToken = (tokenData['refresh_token'] as String?)?.trim();
    final expiresIn = (tokenData['expires_in'] as num?)?.toInt() ?? 3600;
    final grantedScope = (tokenData['scope'] as String?)?.trim();

    if (accessToken.isEmpty) {
      throw StateError('Google erişim anahtarı (access_token) döndürmedi.');
    }
    if (grantedScope == null ||
        grantedScope.isEmpty ||
        !grantedScope.split(RegExp(r'\s+')).contains(scopeAppData)) {
      throw StateError(
        'Gerekli minimum izin ($scopeAppData) verilmedi. Bağlantı reddedildi.',
      );
    }

    final expiryMs =
        DateTime.now().millisecondsSinceEpoch + (expiresIn * 1000);
    await _vault.write(_kAccessToken, accessToken);
    await _vault.write(_kTokenExpiryMs, expiryMs.toString());
    if (refreshToken != null && refreshToken.isNotEmpty) {
      await _vault.write(_kRefreshToken, refreshToken);
    }

    // Fetch account email using the same drive.appdata token (zero extra scopes).
    final email = await _fetchAccountEmail(accessToken);
    if (email != null && email.isNotEmpty) {
      await _vault.write(_kAccountEmail, email);
    }

    return getStatus();
  }

  Future<GoogleSyncResult> syncPayload(
    Map<String, dynamic> localPayload, {
    required Map<String, dynamic> Function(
      Map<String, dynamic> local,
      Map<String, dynamic> remote,
    ) mergeFn,
  }) async {
    var accessToken = await _getValidAccessToken();
    final passphrase = await _vault.read(_kPassphrase);
    final effectivePassphrase =
        (passphrase != null && passphrase.isNotEmpty) ? passphrase : null;

    Future<http.Response> authorizedRequest(
      Future<http.Response> Function(String token) fn,
    ) async {
      var resp = await fn(accessToken);
      if (resp.statusCode == 401) {
        accessToken = await _getValidAccessToken(forceRefresh: true);
        resp = await fn(accessToken);
      }
      return resp;
    }

    // 1. Locate existing sync file in hidden appDataFolder.
    var fileId = await _vault.read(_kDriveFileId);
    if (fileId != null && fileId.isNotEmpty && !_isValidDriveFileId(fileId)) {
      await _vault.delete(_kDriveFileId);
      fileId = null;
    }
    if (fileId == null || fileId.isEmpty) {
      fileId = await _findSyncFileId(authorizedRequest);
    }

    // 2. Download and decrypt/verify remote payload if file exists.
    Map<String, dynamic>? remotePayload;
    if (fileId != null && fileId.isNotEmpty) {
      var safeId = _validateDriveFileId(fileId);
      var dlResp = await authorizedRequest(
        (tok) => _getWithSizeLimit(
          Uri.parse('$_driveFilesEndpoint/${Uri.encodeComponent(safeId)}?alt=media'),
          headers: {'Authorization': 'Bearer $tok'},
          maxBytes: maxEnvelopeBytes,
        ).timeout(const Duration(seconds: 25)),
      );

      if (dlResp.statusCode == 404) {
        await _vault.delete(_kDriveFileId);
        fileId = await _findSyncFileId(authorizedRequest);
        if (fileId != null && fileId.isNotEmpty) {
          safeId = _validateDriveFileId(fileId);
          dlResp = await authorizedRequest(
            (tok) => _getWithSizeLimit(
              Uri.parse('$_driveFilesEndpoint/${Uri.encodeComponent(safeId)}?alt=media'),
              headers: {'Authorization': 'Bearer $tok'},
              maxBytes: maxEnvelopeBytes,
            ).timeout(const Duration(seconds: 25)),
          );
        }
      }

      if (fileId != null && fileId.isNotEmpty) {
        if (dlResp.statusCode < 200 || dlResp.statusCode >= 300) {
          throw StateError(
            'Google Drive senkronizasyon dosyası okunamadı (${dlResp.statusCode}).',
          );
        }
        final rawBody = _decodeUtf8(dlResp, maxBytes: maxEnvelopeBytes).trim();
        if (rawBody.isNotEmpty) {
          final remoteEnvelope = _parseJsonMap(rawBody);
          remotePayload = unwrapPayload(
            remoteEnvelope,
            passphrase: effectivePassphrase,
          );
        }
      }
    }

    // 3. Merge local and remote payloads.
    final merged = remotePayload != null
        ? mergeFn(localPayload, remotePayload)
        : mergeFn(localPayload, const <String, dynamic>{});

    // 4. Wrap (with integrity SHA-256 or E2E encryption if passphrase set) and upload.
    final envelope = wrapPayload(merged, passphrase: effectivePassphrase);
    final envelopeJson = jsonEncode(envelope);

    if (fileId != null && fileId.isNotEmpty) {
      final safeId = _validateDriveFileId(fileId);
      final patchResp = await authorizedRequest(
        (tok) => _httpClient
            .patch(
              Uri.parse(
                '$_driveUploadEndpoint/${Uri.encodeComponent(safeId)}?uploadType=media',
              ),
              headers: {
                'Authorization': 'Bearer $tok',
                'Content-Type': 'application/json; charset=utf-8',
              },
              body: envelopeJson,
            )
            .timeout(const Duration(seconds: 25)),
      );
      if (patchResp.statusCode < 200 || patchResp.statusCode >= 300) {
        throw StateError(
          'Google Drive güncelleme hatası (${patchResp.statusCode}): ${_extractGoogleError(_decodeUtf8(patchResp))}',
        );
      }
    } else {
      final boundary = 'ytm_sync_${_generateRandomBase64Url(12)}';
      final metadataJson = jsonEncode({
        'name': syncFileName,
        'parents': ['appDataFolder'],
        'mimeType': 'application/json',
      });
      final multipartBody = '--$boundary\r\n'
          'Content-Type: application/json; charset=UTF-8\r\n\r\n'
          '$metadataJson\r\n'
          '--$boundary\r\n'
          'Content-Type: application/json; charset=UTF-8\r\n\r\n'
          '$envelopeJson\r\n'
          '--$boundary--';

      final createResp = await authorizedRequest(
        (tok) => _httpClient
            .post(
              Uri.parse(
                '$_driveUploadEndpoint?uploadType=multipart&fields=id',
              ),
              headers: {
                'Authorization': 'Bearer $tok',
                'Content-Type': 'multipart/related; boundary=$boundary',
              },
              body: multipartBody,
            )
            .timeout(const Duration(seconds: 25)),
      );
      if (createResp.statusCode < 200 || createResp.statusCode >= 300) {
        throw StateError(
          'Google Drive kayıt hatası (${createResp.statusCode}): ${_extractGoogleError(_decodeUtf8(createResp))}',
        );
      }
      final created = _parseJsonMap(_decodeUtf8(createResp));
      final newId = (created['id'] as String?)?.trim();
      if (newId != null && newId.isNotEmpty) {
        final validatedNewId = _validateDriveFileId(newId);
        fileId = validatedNewId;
        await _vault.write(_kDriveFileId, validatedNewId);
      }
    }

    final now = DateTime.now();
    await _vault.write(_kLastSyncedMs, now.millisecondsSinceEpoch.toString());
    final email = await _vault.read(_kAccountEmail);

    final favCount = (merged['favorites'] is List)
        ? (merged['favorites'] as List).length
        : 0;
    final plCount = (merged['playlists'] is List)
        ? (merged['playlists'] as List).length
        : 0;
    final artCount = (merged['followedArtists'] is List)
        ? (merged['followedArtists'] as List).length
        : 0;
    final encBadge = effectivePassphrase != null ? ' (uçtan uca şifreli)' : '';

    return GoogleSyncResult(
      mergedPayload: merged,
      summary:
          'Google eşitleme tamamlandı$encBadge: $favCount favori, $plCount liste, $artCount sanatçı',
      accountEmail: (email != null && email.isNotEmpty) ? email : null,
      syncedAt: now,
    );
  }

  Future<void> disconnectAndRevoke() async {
    final refreshToken = await _vault.read(_kRefreshToken);
    final accessToken = await _vault.read(_kAccessToken);
    final tokenToRevoke = (refreshToken != null && refreshToken.isNotEmpty)
        ? refreshToken
        : accessToken;

    try {
      if (tokenToRevoke != null && tokenToRevoke.isNotEmpty) {
        await _httpClient
            .post(
              Uri.parse(_revokeEndpoint),
              headers: const {
                'Content-Type': 'application/x-www-form-urlencoded',
              },
              body: {'token': tokenToRevoke},
            )
            .timeout(const Duration(seconds: 15));
      }
    } catch (_) {
      // Best-effort remote revoke; always wipe local vault in finally.
    } finally {
      final savedGithubToken = await _vault.read(githubTokenKey);
      await _vault.clearAll();
      if (savedGithubToken != null && savedGithubToken.isNotEmpty) {
        await _vault.write(githubTokenKey, savedGithubToken);
      }
    }
  }

  Future<String> _getValidAccessToken({bool forceRefresh = false}) async {
    final accessToken = await _vault.read(_kAccessToken);
    final refreshToken = await _vault.read(_kRefreshToken);
    final expiryRaw = await _vault.read(_kTokenExpiryMs);
    final expiryMs = expiryRaw != null ? int.tryParse(expiryRaw) ?? 0 : 0;
    final nowMs = DateTime.now().millisecondsSinceEpoch;

    if (!forceRefresh &&
        accessToken != null &&
        accessToken.isNotEmpty &&
        expiryMs > nowMs + 60000) {
      return accessToken;
    }

    if (refreshToken == null || refreshToken.isEmpty) {
      if (!forceRefresh && accessToken != null && accessToken.isNotEmpty) {
        return accessToken;
      }
      throw StateError(
        'Google oturumu bulunamadı veya süresi doldu. Lütfen yeniden bağlanın.',
      );
    }

    final clientId = await _vault.read(_kClientId);
    if (clientId == null || clientId.isEmpty) {
      throw StateError('Google OAuth Client ID bulunamadı. Yeniden bağlanın.');
    }
    final clientSecret = await _vault.read(_kClientSecret);

    final body = <String, String>{
      'client_id': clientId,
      'refresh_token': refreshToken,
      'grant_type': 'refresh_token',
    };
    if (clientSecret != null && clientSecret.isNotEmpty) {
      body['client_secret'] = clientSecret;
    }

    final resp = await _httpClient
        .post(
          Uri.parse(_tokenEndpoint),
          headers: const {'Content-Type': 'application/x-www-form-urlencoded'},
          body: body,
        )
        .timeout(const Duration(seconds: 20));

    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      throw StateError(
        'Google oturumu yenilenemedi (${resp.statusCode}): ${_extractGoogleError(_decodeUtf8(resp))}',
      );
    }

    final data = _parseJsonMap(_decodeUtf8(resp));
    final newAccessToken = (data['access_token'] as String?)?.trim() ?? '';
    final expiresIn = (data['expires_in'] as num?)?.toInt() ?? 3600;
    final rotatedRefresh = (data['refresh_token'] as String?)?.trim();

    if (newAccessToken.isEmpty) {
      throw StateError('Google yenileme yanıtında access_token yok.');
    }

    final newExpiryMs =
        DateTime.now().millisecondsSinceEpoch + (expiresIn * 1000);
    await _vault.write(_kAccessToken, newAccessToken);
    await _vault.write(_kTokenExpiryMs, newExpiryMs.toString());
    if (rotatedRefresh != null && rotatedRefresh.isNotEmpty) {
      await _vault.write(_kRefreshToken, rotatedRefresh);
    }
    return newAccessToken;
  }

  Future<String?> _fetchAccountEmail(String accessToken) async {
    try {
      final resp = await _httpClient
          .get(
            Uri.parse(
              '$_driveAboutEndpoint?fields=user(emailAddress,displayName)',
            ),
            headers: {'Authorization': 'Bearer $accessToken'},
          )
          .timeout(const Duration(seconds: 15));
      if (resp.statusCode >= 200 && resp.statusCode < 300) {
        final data = _parseJsonMap(_decodeUtf8(resp));
        final user = data['user'];
        if (user is Map) {
          final email = (user['emailAddress'] as String?)?.trim();
          if (email != null && email.isNotEmpty) {
            return email;
          }
          final displayName = (user['displayName'] as String?)?.trim();
          if (displayName != null && displayName.isNotEmpty) {
            return displayName;
          }
        }
      }
    } catch (_) {
      // Non-fatal: sync still works even if about endpoint fails.
    }
    return null;
  }

  Future<String?> _findSyncFileId(
    Future<http.Response> Function(
      Future<http.Response> Function(String token),
    ) authorizedRequest,
  ) async {
    final uri = Uri.parse(_driveFilesEndpoint).replace(
      queryParameters: {
        'spaces': 'appDataFolder',
        'q': "name='$syncFileName' and trashed=false",
        'fields': 'files(id,name,modifiedTime)',
        'pageSize': '5',
      },
    );
    final resp = await authorizedRequest(
      (tok) => _httpClient
          .get(uri, headers: {'Authorization': 'Bearer $tok'})
          .timeout(const Duration(seconds: 20)),
    );
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      throw StateError(
        'Google Drive uygulama alanı sorgulanamadı (${resp.statusCode}): ${_extractGoogleError(_decodeUtf8(resp))}',
      );
    }
    final data = _parseJsonMap(_decodeUtf8(resp));
    final files = data['files'];
    if (files is List && files.isNotEmpty) {
      final first = files.first;
      if (first is Map && first['id'] is String) {
        final id = (first['id'] as String).trim();
        if (id.isNotEmpty) {
          final validatedId = _validateDriveFileId(id);
          await _vault.write(_kDriveFileId, validatedId);
          return validatedId;
        }
      }
    }
    return null;
  }

  // ---------------------------------------------------------------------------
  // Static Cryptographic & OAuth Helpers (RFC 7636 PKCE + E2E Sync Envelope)
  // ---------------------------------------------------------------------------

  /// Generates a CSPRNG RFC 7636 PKCE code_verifier (64 URL-safe chars).
  static String generateCodeVerifier() {
    return _generateRandomBase64Url(48);
  }

  /// Computes RFC 7636 S256 code_challenge = BASE64URL_NO_PAD(SHA256(ASCII(verifier))).
  static String deriveCodeChallenge(String verifier) {
    if (verifier.length < 43 || verifier.length > 128) {
      throw ArgumentError(
        'PKCE code_verifier uzunluğu 43-128 karakter arasında olmalıdır.',
      );
    }
    final digest = sha256.convert(ascii.encode(verifier));
    return _base64UrlNoPad(Uint8List.fromList(digest.bytes));
  }

  /// Builds the Google OAuth 2.0 Authorization Code + PKCE URI with ONLY `drive.appdata` scope.
  static Uri buildAuthorizationUri({
    required String clientId,
    required String redirectUri,
    required String codeChallenge,
    required String state,
  }) {
    final cleanId = clientId.trim();
    if (cleanId.isEmpty) {
      throw ArgumentError('clientId boş olamaz.');
    }
    return Uri.parse(_authEndpoint).replace(
      queryParameters: {
        'client_id': cleanId,
        'redirect_uri': redirectUri,
        'response_type': 'code',
        'scope': scopeAppData,
        'code_challenge': codeChallenge,
        'code_challenge_method': 'S256',
        'state': state,
        'access_type': 'offline',
        'prompt': 'consent',
      },
    );
  }

  /// Wraps a sync payload in a versioned envelope with SHA-256 integrity or
  /// optional client-side E2E authenticated encryption (PBKDF2-HMAC-SHA256 +
  /// HMAC-SHA256-CTR + Encrypt-then-MAC HMAC-SHA256).
  static Map<String, dynamic> wrapPayload(
    Map<String, dynamic> payload, {
    String? passphrase,
    Uint8List? saltOverride,
    Uint8List? nonceOverride,
    int iterations = defaultPbkdf2Iterations,
  }) {
    final canonical = canonicalJson(payload);
    final plaintext = Uint8List.fromList(utf8.encode(canonical));

    if (passphrase == null || passphrase.isEmpty) {
      final digestHex = sha256.convert(plaintext).toString();
      return <String, dynamic>{
        'schema': schemaVersion,
        'encrypted': false,
        'payload': payload,
        'sha256': digestHex,
      };
    }

    if (iterations < 1000 || iterations > 1000000) {
      throw ArgumentError('Geçersiz PBKDF2 iterasyon sayısı: $iterations');
    }

    final salt = saltOverride ?? _randomBytes(16);
    final nonce = nonceOverride ?? _randomBytes(16);
    if (salt.length != 16 || nonce.length != 16) {
      throw ArgumentError('salt ve nonce 16 bayt olmalıdır.');
    }

    final keys = _deriveKeys(passphrase, salt, iterations);
    final ciphertext = _xorHmacSha256Ctr(plaintext, keys.encKey, nonce);
    final mac = _computeEnvelopeMac(
      macKey: keys.macKey,
      salt: salt,
      nonce: nonce,
      iterations: iterations,
      ciphertext: ciphertext,
    );

    return <String, dynamic>{
      'schema': schemaVersion,
      'encrypted': true,
      'alg': cipherAlgorithm,
      'iterations': iterations,
      'salt': base64Encode(salt),
      'nonce': base64Encode(nonce),
      'ciphertext': base64Encode(ciphertext),
      'mac': base64Encode(mac),
    };
  }

  /// Verifies integrity and decrypts (if encrypted) a sync envelope.
  static Map<String, dynamic> unwrapPayload(
    Map<String, dynamic> envelope, {
    String? passphrase,
  }) {
    final schema = envelope['schema'];
    if (schema != schemaVersion) {
      throw FormatException('Desteklenmeyen senkronizasyon şeması: $schema');
    }

    final isEncrypted = envelope['encrypted'] == true;
    if (!isEncrypted) {
      if (passphrase != null && passphrase.isNotEmpty) {
        throw StateError(
          'Güvenlik nedeniyle şifresiz senkronizasyon verisi reddedildi: '
          'bu cihazda uçtan uca şifreleme parolası aktif.',
        );
      }
      final payload = envelope['payload'];
      final expectedSha = envelope['sha256'];
      if (payload is! Map || expectedSha is! String || expectedSha.isEmpty) {
        throw const FormatException('Senkronizasyon paketi eksik veya bozuk.');
      }
      final payloadMap = Map<String, dynamic>.from(payload);
      final actualSha =
          sha256.convert(utf8.encode(canonicalJson(payloadMap))).toString();
      if (!_constantTimeEquals(
        ascii.encode(actualSha.toLowerCase()),
        ascii.encode(expectedSha.trim().toLowerCase()),
      )) {
        throw StateError(
          'Veri bütünlüğü doğrulaması (SHA-256) başarısız: dosya değiştirilmiş olabilir.',
        );
      }
      return payloadMap;
    }

    if (passphrase == null || passphrase.isEmpty) {
      throw StateError(
        'Bu Google senkronizasyon verisi şifreli. Devam etmek için eşitleme parolanızı girin.',
      );
    }

    final alg = envelope['alg'];
    if (alg != cipherAlgorithm) {
      throw FormatException('Desteklenmeyen şifreleme algoritması: $alg');
    }
    final iterations = envelope['iterations'];
    if (iterations is! int || iterations < 1000 || iterations > 1000000) {
      throw const FormatException('Geçersiz şifreleme iterasyon değeri.');
    }

    final saltB64 = envelope['salt'];
    final nonceB64 = envelope['nonce'];
    final ciphertextB64 = envelope['ciphertext'];
    final macB64 = envelope['mac'];
    if (saltB64 is! String ||
        nonceB64 is! String ||
        ciphertextB64 is! String ||
        macB64 is! String) {
      throw const FormatException('Şifreli senkronizasyon paketi eksik alan içeriyor.');
    }
    if (saltB64.length > 64 ||
        nonceB64.length > 64 ||
        macB64.length > 128 ||
        ciphertextB64.length > maxCiphertextBase64Length) {
      throw const FormatException('Şifreli senkronizasyon paketi boyut sınırını aşıyor.');
    }

    final salt = Uint8List.fromList(base64Decode(saltB64));
    final nonce = Uint8List.fromList(base64Decode(nonceB64));
    final ciphertext = Uint8List.fromList(base64Decode(ciphertextB64));
    final providedMac = Uint8List.fromList(base64Decode(macB64));

    if (salt.length != 16 ||
        nonce.length != 16 ||
        providedMac.length != 32 ||
        ciphertext.length > maxEnvelopeBytes) {
      throw const FormatException('Şifreli paket parametre boyutları geçersiz.');
    }

    final keys = _deriveKeys(passphrase, salt, iterations);
    final expectedMac = _computeEnvelopeMac(
      macKey: keys.macKey,
      salt: salt,
      nonce: nonce,
      iterations: iterations,
      ciphertext: ciphertext,
    );

    if (!_constantTimeEquals(expectedMac, providedMac)) {
      throw StateError(
        'Şifre çözme başarısız: eşitleme parolası yanlış veya veri bozulmuş.',
      );
    }

    final plaintext = _xorHmacSha256Ctr(ciphertext, keys.encKey, nonce);
    final decoded = jsonDecode(utf8.decode(plaintext));
    if (decoded is! Map) {
      throw const FormatException('Çözülen senkronizasyon verisi geçerli JSON nesnesi değil.');
    }
    return Map<String, dynamic>.from(decoded);
  }

  /// Deterministic canonical JSON (sorted object keys, compact separators) for
  /// identical SHA-256 hashes and ciphertexts across Dart and Python.
  static String canonicalJson(Object? value) {
    if (value == null || value is bool || value is num || value is String) {
      return jsonEncode(value);
    }
    if (value is List) {
      final buf = StringBuffer('[');
      for (var i = 0; i < value.length; i++) {
        if (i > 0) buf.write(',');
        buf.write(canonicalJson(value[i]));
      }
      buf.write(']');
      return buf.toString();
    }
    if (value is Map) {
      final keys = value.keys.map((k) => k.toString()).toList()..sort();
      final buf = StringBuffer('{');
      for (var i = 0; i < keys.length; i++) {
        if (i > 0) buf.write(',');
        final k = keys[i];
        buf.write(jsonEncode(k));
        buf.write(':');
        buf.write(canonicalJson(value[k]));
      }
      buf.write('}');
      return buf.toString();
    }
    return jsonEncode(value);
  }

  static ({Uint8List encKey, Uint8List macKey}) _deriveKeys(
    String passphrase,
    Uint8List salt,
    int iterations,
  ) {
    final masterKey = _pbkdf2HmacSha256(
      utf8.encode(passphrase),
      salt,
      iterations,
      32,
    );
    final encKey = Uint8List.fromList(
      Hmac(sha256, masterKey).convert(ascii.encode('ytm-enc-v1')).bytes,
    );
    final macKey = Uint8List.fromList(
      Hmac(sha256, masterKey).convert(ascii.encode('ytm-mac-v1')).bytes,
    );
    return (encKey: encKey, macKey: macKey);
  }

  static Uint8List _pbkdf2HmacSha256(
    List<int> password,
    List<int> salt,
    int iterations,
    int dkLen,
  ) {
    final hmac = Hmac(sha256, password);
    const hashLen = 32;
    final blockCount = (dkLen + hashLen - 1) ~/ hashLen;
    final out = Uint8List(blockCount * hashLen);

    for (var blockIndex = 1; blockIndex <= blockCount; blockIndex++) {
      final blockInput = Uint8List(salt.length + 4)
        ..setRange(0, salt.length, salt);
      blockInput[salt.length] = (blockIndex >> 24) & 0xff;
      blockInput[salt.length + 1] = (blockIndex >> 16) & 0xff;
      blockInput[salt.length + 2] = (blockIndex >> 8) & 0xff;
      blockInput[salt.length + 3] = blockIndex & 0xff;

      var u = hmac.convert(blockInput).bytes;
      final t = Uint8List.fromList(u);
      for (var i = 1; i < iterations; i++) {
        u = hmac.convert(u).bytes;
        for (var j = 0; j < hashLen; j++) {
          t[j] ^= u[j];
        }
      }
      out.setRange((blockIndex - 1) * hashLen, blockIndex * hashLen, t);
    }
    return Uint8List.sublistView(out, 0, dkLen);
  }

  static Uint8List _xorHmacSha256Ctr(
    Uint8List input,
    Uint8List encKey,
    Uint8List nonce,
  ) {
    final hmac = Hmac(sha256, encKey);
    final output = Uint8List(input.length);
    final counterBlock = Uint8List(nonce.length + 4)..setRange(0, nonce.length, nonce);

    var offset = 0;
    var counter = 0;
    while (offset < input.length) {
      counterBlock[nonce.length] = (counter >> 24) & 0xff;
      counterBlock[nonce.length + 1] = (counter >> 16) & 0xff;
      counterBlock[nonce.length + 2] = (counter >> 8) & 0xff;
      counterBlock[nonce.length + 3] = counter & 0xff;

      final keystream = hmac.convert(counterBlock).bytes;
      final chunkLen = min(keystream.length, input.length - offset);
      for (var i = 0; i < chunkLen; i++) {
        output[offset + i] = input[offset + i] ^ keystream[i];
      }
      offset += chunkLen;
      counter++;
    }
    return output;
  }

  static Uint8List _computeEnvelopeMac({
    required Uint8List macKey,
    required Uint8List salt,
    required Uint8List nonce,
    required int iterations,
    required Uint8List ciphertext,
  }) {
    final prefix = ascii.encode('$schemaVersion|');
    final macInput = Uint8List(
      prefix.length + salt.length + nonce.length + 4 + ciphertext.length,
    );
    var pos = 0;
    macInput.setRange(pos, pos + prefix.length, prefix);
    pos += prefix.length;
    macInput.setRange(pos, pos + salt.length, salt);
    pos += salt.length;
    macInput.setRange(pos, pos + nonce.length, nonce);
    pos += nonce.length;
    macInput[pos] = (iterations >> 24) & 0xff;
    macInput[pos + 1] = (iterations >> 16) & 0xff;
    macInput[pos + 2] = (iterations >> 8) & 0xff;
    macInput[pos + 3] = iterations & 0xff;
    pos += 4;
    macInput.setRange(pos, pos + ciphertext.length, ciphertext);

    return Uint8List.fromList(Hmac(sha256, macKey).convert(macInput).bytes);
  }

  static Uint8List _randomBytes(int length) {
    final rng = Random.secure();
    final bytes = Uint8List(length);
    for (var i = 0; i < length; i++) {
      bytes[i] = rng.nextInt(256);
    }
    return bytes;
  }

  static String _generateRandomBase64Url(int byteLength) {
    return _base64UrlNoPad(_randomBytes(byteLength));
  }

  static String _base64UrlNoPad(Uint8List bytes) {
    return base64UrlEncode(bytes).replaceAll('=', '');
  }

  static bool _constantTimeEquals(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a[i] ^ b[i];
    }
    return diff == 0;
  }

  static bool _isValidDriveFileId(String value) {
    return _driveFileIdRegex.hasMatch(value.trim());
  }

  static String _validateDriveFileId(String rawId) {
    final clean = rawId.trim();
    if (!_driveFileIdRegex.hasMatch(clean)) {
      throw const FormatException('Geçersiz Google Drive dosya kimliği.');
    }
    return clean;
  }

  Future<http.Response> _getWithSizeLimit(
    Uri uri, {
    Map<String, String>? headers,
    required int maxBytes,
  }) async {
    final req = http.Request('GET', uri);
    if (headers != null) {
      req.headers.addAll(headers);
    }
    final streamed = await _httpClient.send(req);
    final declaredLength = streamed.contentLength;
    if (declaredLength != null && declaredLength > maxBytes) {
      throw StateError('Google Drive dosyası izin verilen boyut sınırını aşıyor.');
    }
    final builder = BytesBuilder(copy: false);
    var total = 0;
    await for (final chunk in streamed.stream) {
      total += chunk.length;
      if (total > maxBytes) {
        throw StateError('Google Drive dosyası izin verilen boyut sınırını aşıyor.');
      }
      builder.add(chunk);
    }
    return http.Response.bytes(
      builder.takeBytes(),
      streamed.statusCode,
      headers: streamed.headers,
      request: streamed.request,
    );
  }

  static String _decodeUtf8(
    http.Response resp, {
    int maxBytes = maxApiResponseBytes,
  }) {
    if (resp.bodyBytes.length > maxBytes) {
      throw StateError('Google API yanıtı izin verilen boyut sınırını aşıyor.');
    }
    return utf8.decode(resp.bodyBytes, allowMalformed: true);
  }

  static Map<String, dynamic> _parseJsonMap(String body) {
    final decoded = jsonDecode(body);
    if (decoded is! Map) {
      throw const FormatException('Beklenen JSON nesnesi alınamadı.');
    }
    return Map<String, dynamic>.from(decoded);
  }

  static String _extractGoogleError(String body) {
    try {
      final decoded = jsonDecode(body);
      if (decoded is Map) {
        final desc = decoded['error_description'];
        if (desc is String && desc.isNotEmpty) return desc;
        final err = decoded['error'];
        if (err is Map && err['message'] is String) {
          return err['message'] as String;
        }
        if (err is String && err.isNotEmpty) return err;
      }
    } catch (_) {
      // Ignore parse failures and return concise fallback.
    }
    return 'Google API isteği reddedildi';
  }

  static void _writeHtmlResponse(
    HttpResponse response,
    int statusCode,
    String title,
    String message,
  ) {
    final safeTitle = _htmlEscape.convert(title);
    final safeMessage = _htmlEscape.convert(message);
    response.statusCode = statusCode;
    response.headers.contentType = ContentType.html;
    response.headers.set('Cache-Control', 'no-store');
    response.headers.set('X-Content-Type-Options', 'nosniff');
    response.headers.set(
      'Content-Security-Policy',
      "default-src 'none'; style-src 'unsafe-inline'",
    );
    response.write('''<!DOCTYPE html>
<html lang="tr">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1" />
  <title>YTM Terminal — $safeTitle</title>
  <style>
    body {
      background: #000000;
      color: #F3F6FA;
      font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif;
      display: flex;
      align-items: center;
      justify-content: center;
      min-height: 100vh;
      margin: 0;
      padding: 24px;
      box-sizing: border-box;
    }
    .card {
      max-width: 420px;
      background: #0B0E11;
      border: 1px solid #1F262E;
      border-radius: 16px;
      padding: 24px;
      text-align: center;
    }
    h1 { color: #00FF66; font-size: 20px; margin: 0 0 12px 0; }
    p { color: #9BA7B4; font-size: 14px; line-height: 1.5; margin: 0; }
  </style>
</head>
<body>
  <div class="card">
    <h1>$safeTitle</h1>
    <p>$safeMessage</p>
  </div>
</body>
</html>''');
  }
}
