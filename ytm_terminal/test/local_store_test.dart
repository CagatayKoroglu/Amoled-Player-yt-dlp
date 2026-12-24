import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:ytm_terminal/models/track.dart';
import 'package:ytm_terminal/services/local_store.dart';
import 'package:ytm_terminal/services/update_service.dart';

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('ytm_local_store_test_');
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  test('SQLite v1 -> v5 migration preserves favorites and history data', () async {
    final dbPath = p.join(tempDir.path, 'migrate_v1_to_v5.db');
    final v1Db = await openDatabase(
      dbPath,
      version: 1,
      onCreate: (db, version) async {
        await db.execute('''
          CREATE TABLE favorites (
            videoId TEXT PRIMARY KEY,
            title TEXT NOT NULL,
            artist TEXT NOT NULL,
            durationSeconds INTEGER,
            sourceType TEXT NOT NULL,
            addedAt INTEGER NOT NULL
          )
        ''');
        await db.execute('''
          CREATE TABLE history (
            videoId TEXT PRIMARY KEY,
            title TEXT NOT NULL,
            artist TEXT NOT NULL,
            durationSeconds INTEGER,
            sourceType TEXT NOT NULL,
            playedAt INTEGER NOT NULL
          )
        ''');
      },
    );
    await v1Db.insert('favorites', {
      'videoId': 'abc12345678',
      'title': 'Fav Song',
      'artist': 'Fav Artist',
      'durationSeconds': 200,
      'sourceType': 'SONG',
      'addedAt': 1000,
    });
    await v1Db.insert('history', {
      'videoId': 'hist1234567',
      'title': 'Hist Song',
      'artist': 'Hist Artist',
      'durationSeconds': 180,
      'sourceType': 'SONG',
      'playedAt': 2000,
    });
    await v1Db.close();

    final store = LocalStore(dbPath: dbPath);
    try {
      final favs = await store.getFavorites();
      expect(favs, hasLength(1));
      expect(favs.first.videoId, 'abc12345678');

      final history = await store.getRecentHistory();
      expect(history, hasLength(1));
      expect(history.first.videoId, 'hist1234567');

      await store.followArtist('UC_ARTIST_1', 'Test Artist');
      await store.blockArtist(artistId: 'UC_BLOCK_1', name: 'Blocked Artist');
      final plId = await store.createPlaylist('Roadtrip');
      await store.addTrackToPlaylist(
        plId,
        const Track(
          videoId: 'plTrack1234',
          title: 'Road Song',
          artist: 'Road Artist',
          durationSeconds: 240,
          sourceType: 'SONG',
        ),
      );
      await store.setPref('sample_pref', 'ok');

      expect(await store.getFollowedArtists(), hasLength(1));
      expect(await store.getBlockedArtists(), hasLength(1));
      expect(await store.getPlaylists(), hasLength(1));
      expect(await store.getPlaylistTracks(plId), hasLength(1));
      expect(await store.getPref('sample_pref'), 'ok');
    } finally {
      await store.close();
    }
  });

  test('isLibraryEmpty tracks favorites, followed, blocked, and playlists', () async {
    final dbPath = p.join(tempDir.path, 'empty_check.db');
    final store = LocalStore(dbPath: dbPath);
    try {
      expect(await store.isLibraryEmpty(), isTrue);

      await store.followArtist('UC123', 'Artist One');
      expect(await store.isLibraryEmpty(), isFalse);
      await store.unfollowArtist('UC123');
      expect(await store.isLibraryEmpty(), isTrue);

      const track = Track(
        videoId: 'favId123456',
        title: 'Fav',
        artist: 'Singer',
      );
      await store.toggleFavorite(track);
      expect(await store.isLibraryEmpty(), isFalse);
      await store.toggleFavorite(track);
      expect(await store.isLibraryEmpty(), isTrue);

      final blocked = await store.blockArtist(name: 'Nope');
      expect(await store.isLibraryEmpty(), isFalse);
      await store.unblockArtist(artistKey: blocked.artistKey);
      expect(await store.isLibraryEmpty(), isTrue);

      final plId = await store.createPlaylist('Empty List');
      expect(await store.isLibraryEmpty(), isFalse);
      await store.deletePlaylist(plId);
      expect(await store.isLibraryEmpty(), isTrue);
    } finally {
      await store.close();
    }
  });

  test('exportSyncSnapshot and importSyncJson round-trip all collections', () async {
    final src = LocalStore(dbPath: p.join(tempDir.path, 'src.db'));
    final dst = LocalStore(dbPath: p.join(tempDir.path, 'dst.db'));
    try {
      await src.toggleFavorite(const Track(
        videoId: 'favTrack123',
        title: 'Midnight',
        artist: 'Synth',
        durationSeconds: 210,
      ));
      await src.followArtist('UC_FOLLOW_1', 'Follow Me');
      await src.blockArtist(artistId: 'UC_BLK_1', name: 'Block Me');
      final plId = await src.createPlaylist('Night Drive');
      await src.addTrackToPlaylist(
        plId,
        const Track(
          videoId: 'plItem12345',
          title: 'Cruise',
          artist: 'Driver',
          durationSeconds: 195,
        ),
      );
      await src.setPref('auth_token', 'SHOULD_NOT_EXPORT');

      final snapshot = await src.exportSyncSnapshot();
      expect(snapshot.keys.toSet(), {
        'favorites',
        'followedArtists',
        'blockedArtists',
        'playlists',
      });
      final rawJson = jsonEncode(snapshot);
      expect(rawJson.contains('SHOULD_NOT_EXPORT'), isFalse);

      await dst.importSyncJson(rawJson);

      expect(await dst.isLibraryEmpty(), isFalse);
      final favs = await dst.getFavorites();
      expect(favs.map((t) => t.videoId), ['favTrack123']);
      final followed = await dst.getFollowedArtists();
      expect(followed.map((a) => a.artistId), ['UC_FOLLOW_1']);
      final blocked = await dst.getBlockedArtists();
      expect(blocked.map((b) => b.artistId), ['UC_BLK_1']);
      final playlists = await dst.getPlaylists();
      expect(playlists, hasLength(1));
      expect(playlists.first.name, 'Night Drive');
      final plTracks = await dst.getPlaylistTracks(playlists.first.id);
      expect(plTracks.map((t) => t.videoId), ['plItem12345']);
    } finally {
      await src.close();
      await dst.close();
    }
  });

  test('DeviceBackupService degrades gracefully on non-Android hosts', () async {
    expect(DeviceBackupService.isSupported, isFalse);
    expect(await DeviceBackupService.hasLibraryBackup(), isFalse);
    expect(await DeviceBackupService.readLibraryBackup(), isNull);
    expect(await DeviceBackupService.saveLibraryBackup('{}'), isFalse);
    expect(await DeviceBackupService.pickAndReadLibraryBackup(), isNull);
  });

  test('UpdateService.checkApkSignatureMatch handles mismatch and non-Android', () async {
    final defaultSvc = const UpdateService();
    final unknown = await defaultSvc.checkApkSignatureMatch('test.apk');
    expect(unknown.isKnown, isFalse);
    expect(unknown.isMismatch, isFalse);

    final mismatchSvc = UpdateService(
      signatureChecker: (_) async => const ApkSignatureCheck(
        matches: false,
        packageMatches: true,
        installedCert: '0123456789abcdef',
        apkCert: 'fedcba9876543210',
      ),
    );
    final check = await mismatchSvc.checkApkSignatureMatch('update.apk');
    expect(check.isKnown, isTrue);
    expect(check.isMismatch, isTrue);
    expect(check.installedCert, '0123456789abcdef');
    expect(check.apkCert, 'fedcba9876543210');
  });
}
