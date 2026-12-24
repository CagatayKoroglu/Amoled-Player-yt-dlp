import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../models/track.dart';

class UserPlaylist {
  final int id;
  final String name;
  final int trackCount;

  const UserPlaylist({
    required this.id,
    required this.name,
    required this.trackCount,
  });
}

class FollowedArtist {
  final String artistId;
  final String name;

  const FollowedArtist({
    required this.artistId,
    required this.name,
  });
}

class BlockedArtist {
  final String artistKey;
  final String? artistId;
  final String name;

  const BlockedArtist({
    required this.artistKey,
    this.artistId,
    required this.name,
  });

  static String buildKey({String? artistId, required String name}) {
    final cleanId = (artistId ?? '').trim();
    if (cleanId.isNotEmpty) return cleanId;
    return 'name:${name.trim().toLowerCase()}';
  }

  /// Checks whether [trackArtistId] / [trackArtistName] matches this blocked entry.
  /// Handles single artists as well as collaborations (`feat.`, `ft.`, `&`, `,`, `ve`, `x`).
  bool matches({String? trackArtistId, required String trackArtistName}) {
    final targetId = (trackArtistId ?? '').trim();
    if (artistId != null &&
        artistId!.trim().isNotEmpty &&
        targetId.isNotEmpty &&
        artistId!.trim() == targetId) {
      return true;
    }

    final blockedNorm = name.trim().toLowerCase();
    if (blockedNorm.isEmpty) return false;
    final targetNorm = trackArtistName.trim().toLowerCase();
    if (targetNorm == blockedNorm) return true;

    final parts = targetNorm.split(
      RegExp(r'\s*(?:,|&|\bfeat\.?|\bft\.?|\bve\b|\bx\b|\|)\s*'),
    );
    return parts.any((part) => part.trim() == blockedNorm);
  }
}

/// Portable SQLite storage for favorites, history, and custom playlists.
class LocalStore {
  static const int maxSyncJsonBytes = 5 * 1024 * 1024;
  static const int maxSyncFavorites = 10000;
  static const int maxSyncArtists = 5000;
  static const int maxSyncBlockedArtists = 5000;
  static const int maxSyncPlaylists = 500;
  static const int maxSyncTracksPerPlaylist = 10000;
  static const int maxSyncTotalTracks = 10000;
  static const int maxShortTextLength = 200;
  static const int maxIdLength = 128;
  static const int maxArtistKeyLength = 256;
  static const int maxDurationSeconds = 864000;

  static final RegExp validVideoIdRegex = RegExp(r'^[A-Za-z0-9_-]{6,32}$');
  static final RegExp _validSourceTypeRegex = RegExp(r'^[A-Z0-9_-]{1,24}$');
  static final RegExp _controlCharsRegex =
      RegExp(r'[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]');

  final String? _customDbPath;
  Database? _db;

  LocalStore({String? dbPath}) : _customDbPath = dbPath;

  Future<Database> _database() async {
    if (_db != null) return _db!;

    if (Platform.isWindows || Platform.isLinux) {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
    }

    final dbPath = _customDbPath ?? await _resolveDbPath();
    _db = await openDatabase(
      dbPath,
      version: 5,
      onCreate: (db, version) async {
        await _createV1Tables(db);
        await _createV2Tables(db);
        await _createV3Tables(db);
        await _createV4Tables(db);
        await _createV5Tables(db);
      },
      onUpgrade: (db, oldVersion, newVersion) async {
        if (oldVersion < 2) {
          await _createV2Tables(db);
        }
        if (oldVersion < 3) {
          await _createV3Tables(db);
        }
        if (oldVersion < 4) {
          await _createV4Tables(db);
        }
        if (oldVersion < 5) {
          await _createV5Tables(db);
        }
      },
    );
    return _db!;
  }

  Future<void> _createV1Tables(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS favorites (
        videoId TEXT PRIMARY KEY,
        title TEXT NOT NULL,
        artist TEXT NOT NULL,
        durationSeconds INTEGER,
        sourceType TEXT NOT NULL,
        addedAt INTEGER NOT NULL
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS history (
        videoId TEXT PRIMARY KEY,
        title TEXT NOT NULL,
        artist TEXT NOT NULL,
        durationSeconds INTEGER,
        sourceType TEXT NOT NULL,
        playedAt INTEGER NOT NULL
      )
    ''');
  }

  Future<void> _createV2Tables(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS playlists (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        name TEXT NOT NULL,
        createdAt INTEGER NOT NULL
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS playlist_tracks (
        playlistId INTEGER NOT NULL,
        videoId TEXT NOT NULL,
        title TEXT NOT NULL,
        artist TEXT NOT NULL,
        durationSeconds INTEGER,
        sourceType TEXT NOT NULL,
        addedAt INTEGER NOT NULL,
        PRIMARY KEY (playlistId, videoId)
      )
    ''');
  }

  Future<void> _createV3Tables(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS followed_artists (
        artistId TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        followedAt INTEGER NOT NULL
      )
    ''');
  }

  Future<void> _createV4Tables(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS app_prefs (
        key TEXT PRIMARY KEY,
        value TEXT NOT NULL
      )
    ''');
  }

  Future<void> _createV5Tables(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS blocked_artists (
        artistKey TEXT PRIMARY KEY,
        artistId TEXT,
        name TEXT NOT NULL,
        blockedAt INTEGER NOT NULL
      )
    ''');
  }

  Future<String?> getPref(String key) async {
    final db = await _database();
    final rows = await db.query(
      'app_prefs',
      columns: ['value'],
      where: 'key = ?',
      whereArgs: [key],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return rows.first['value'] as String?;
  }

  Future<void> setPref(String key, String value) async {
    final db = await _database();
    await db.insert(
      'app_prefs',
      {'key': key, 'value': value},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<void> deletePref(String key) async {
    final db = await _database();
    await db.delete(
      'app_prefs',
      where: 'key = ?',
      whereArgs: [key],
    );
  }

  Future<String> _resolveDbPath() async {
    if (Platform.isWindows) {
      final exeDir = File(Platform.resolvedExecutable).parent.path;
      final dataDir = Directory(p.join(exeDir, 'data'));
      if (!await dataDir.exists()) {
        await dataDir.create(recursive: true);
      }
      return p.join(dataDir.path, 'ytm_terminal.db');
    }
    final appDir = await getApplicationDocumentsDirectory();
    return p.join(appDir.path, 'ytm_terminal.db');
  }

  Future<List<Track>> getFavorites() async {
    final db = await _database();
    final rows = await db.query('favorites', orderBy: 'addedAt DESC');
    return rows.map(Track.fromMap).toList();
  }

  Future<bool> isFavorite(String videoId) async {
    final db = await _database();
    final rows = await db.query(
      'favorites',
      columns: ['videoId'],
      where: 'videoId = ?',
      whereArgs: [videoId],
      limit: 1,
    );
    return rows.isNotEmpty;
  }

  Future<bool> toggleFavorite(Track track) async {
    final db = await _database();
    final exists = await isFavorite(track.videoId);
    if (exists) {
      await db.delete(
        'favorites',
        where: 'videoId = ?',
        whereArgs: [track.videoId],
      );
      return false;
    }
    await db.insert(
      'favorites',
      {
        ...track.toMap(),
        'addedAt': DateTime.now().millisecondsSinceEpoch,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    return true;
  }

  Future<void> recordHistory(Track track) async {
    final db = await _database();
    await db.insert(
      'history',
      {
        ...track.toMap(),
        'playedAt': DateTime.now().millisecondsSinceEpoch,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<List<Track>> getRecentHistory({int limit = 20}) async {
    final db = await _database();
    final rows = await db.query(
      'history',
      orderBy: 'playedAt DESC',
      limit: limit,
    );
    return rows.map(Track.fromMap).toList();
  }

  Future<List<UserPlaylist>> getPlaylists() async {
    final db = await _database();
    final rows = await db.rawQuery('''
      SELECT p.id, p.name, COUNT(pt.videoId) AS trackCount
      FROM playlists p
      LEFT JOIN playlist_tracks pt ON pt.playlistId = p.id
      GROUP BY p.id, p.name
      ORDER BY p.createdAt DESC
    ''');
    return rows
        .map((r) => UserPlaylist(
              id: r['id'] as int,
              name: r['name'] as String,
              trackCount: (r['trackCount'] as int?) ?? 0,
            ))
        .toList();
  }

  Future<int> createPlaylist(String name) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) {
      throw ArgumentError('Playlist name cannot be empty');
    }
    final db = await _database();
    return db.insert('playlists', {
      'name': trimmed,
      'createdAt': DateTime.now().millisecondsSinceEpoch,
    });
  }

  Future<void> deletePlaylist(int playlistId) async {
    final db = await _database();
    await db.transaction((txn) async {
      await txn.delete(
        'playlist_tracks',
        where: 'playlistId = ?',
        whereArgs: [playlistId],
      );
      await txn.delete(
        'playlists',
        where: 'id = ?',
        whereArgs: [playlistId],
      );
    });
  }

  Future<List<Track>> getPlaylistTracks(int playlistId) async {
    final db = await _database();
    final rows = await db.query(
      'playlist_tracks',
      where: 'playlistId = ?',
      whereArgs: [playlistId],
      orderBy: 'addedAt ASC',
    );
    return rows.map(Track.fromMap).toList();
  }

  Future<void> addTrackToPlaylist(int playlistId, Track track) async {
    final db = await _database();
    await db.insert(
      'playlist_tracks',
      {
        'playlistId': playlistId,
        ...track.toMap(),
        'addedAt': DateTime.now().millisecondsSinceEpoch,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<void> removeTrackFromPlaylist(int playlistId, String videoId) async {
    final db = await _database();
    await db.delete(
      'playlist_tracks',
      where: 'playlistId = ? AND videoId = ?',
      whereArgs: [playlistId, videoId],
    );
  }

  Future<List<FollowedArtist>> getFollowedArtists() async {
    final db = await _database();
    final rows = await db.query('followed_artists', orderBy: 'followedAt DESC');
    return rows
        .map((r) => FollowedArtist(
              artistId: r['artistId'] as String,
              name: r['name'] as String,
            ))
        .toList();
  }

  Future<bool> isArtistFollowed(String artistId) async {
    final db = await _database();
    final rows = await db.query(
      'followed_artists',
      columns: ['artistId'],
      where: 'artistId = ?',
      whereArgs: [artistId],
      limit: 1,
    );
    return rows.isNotEmpty;
  }

  Future<void> followArtist(String artistId, String name) async {
    final db = await _database();
    await db.insert(
      'followed_artists',
      {
        'artistId': artistId,
        'name': name.trim(),
        'followedAt': DateTime.now().millisecondsSinceEpoch,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<void> unfollowArtist(String artistId) async {
    final db = await _database();
    await db.delete(
      'followed_artists',
      where: 'artistId = ?',
      whereArgs: [artistId],
    );
  }

  Future<List<BlockedArtist>> getBlockedArtists() async {
    final db = await _database();
    final rows = await db.query('blocked_artists', orderBy: 'blockedAt DESC');
    return rows
        .map((r) => BlockedArtist(
              artistKey: r['artistKey'] as String,
              artistId: r['artistId'] as String?,
              name: r['name'] as String,
            ))
        .toList();
  }

  Future<BlockedArtist> blockArtist({
    String? artistId,
    required String name,
  }) async {
    final cleanName = name.trim();
    if (cleanName.isEmpty) {
      throw ArgumentError('Artist name cannot be empty');
    }
    final cleanId = (artistId ?? '').trim();
    final key = BlockedArtist.buildKey(artistId: cleanId, name: cleanName);
    final db = await _database();
    await db.transaction((txn) async {
      await txn.insert(
        'blocked_artists',
        {
          'artistKey': key,
          'artistId': cleanId.isEmpty ? null : cleanId,
          'name': cleanName,
          'blockedAt': DateTime.now().millisecondsSinceEpoch,
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      if (cleanId.isNotEmpty) {
        await txn.delete(
          'followed_artists',
          where: 'artistId = ?',
          whereArgs: [cleanId],
        );
      }
      await txn.delete(
        'followed_artists',
        where: 'LOWER(name) = LOWER(?)',
        whereArgs: [cleanName],
      );
    });
    return BlockedArtist(
      artistKey: key,
      artistId: cleanId.isEmpty ? null : cleanId,
      name: cleanName,
    );
  }

  Future<void> unblockArtist({
    String? artistKey,
    String? artistId,
    String? name,
  }) async {
    final db = await _database();
    if (artistKey != null && artistKey.trim().isNotEmpty) {
      await db.delete(
        'blocked_artists',
        where: 'artistKey = ?',
        whereArgs: [artistKey.trim()],
      );
      return;
    }
    final cleanId = (artistId ?? '').trim();
    if (cleanId.isNotEmpty) {
      await db.delete(
        'blocked_artists',
        where: 'artistId = ? OR artistKey = ?',
        whereArgs: [cleanId, cleanId],
      );
    }
    final cleanName = (name ?? '').trim();
    if (cleanName.isNotEmpty) {
      await db.delete(
        'blocked_artists',
        where: 'LOWER(name) = LOWER(?) OR artistKey = ?',
        whereArgs: [cleanName, 'name:${cleanName.toLowerCase()}'],
      );
    }
  }

  Future<bool> isLibraryEmpty() async {
    final db = await _database();
    for (final table in const [
      'favorites',
      'followed_artists',
      'blocked_artists',
      'playlists',
    ]) {
      final rows = await db.rawQuery('SELECT 1 FROM $table LIMIT 1');
      if (rows.isNotEmpty) {
        return false;
      }
    }
    return true;
  }

  Future<Map<String, dynamic>> exportSyncSnapshot() async {
    final favs = await getFavorites();
    final artists = await getFollowedArtists();
    final blocked = await getBlockedArtists();
    final playlists = await getPlaylists();
    final plList = <Map<String, dynamic>>[];
    for (final pl in playlists) {
      final tracks = await getPlaylistTracks(pl.id);
      plList.add({
        'name': pl.name,
        'tracks': tracks.map((t) => t.toMap()).toList(),
      });
    }
    return {
      'favorites': favs.map((t) => t.toMap()).toList(),
      'followedArtists': artists
          .map((a) => {'artistId': a.artistId, 'name': a.name})
          .toList(),
      'blockedArtists': blocked
          .map((b) => {
                'artistKey': b.artistKey,
                if (b.artistId != null) 'artistId': b.artistId,
                'name': b.name,
              })
          .toList(),
      'playlists': plList,
    };
  }

  static String? _safeId(Object? value, {int maxLen = maxIdLength}) {
    if (value is! String) return null;
    final clean = value.trim();
    if (clean.isEmpty ||
        clean.length > maxLen ||
        RegExp(r'\s').hasMatch(clean) ||
        _controlCharsRegex.hasMatch(clean)) {
      return null;
    }
    return clean;
  }

  static String? _safeVideoId(Object? value) {
    if (value is! String) return null;
    final clean = value.trim();
    return validVideoIdRegex.hasMatch(clean) ? clean : null;
  }

  static String? _safeText(
    Object? value, {
    int maxLen = maxShortTextLength,
  }) {
    if (value is! String) return null;
    final clean = value.trim();
    if (clean.isEmpty || _controlCharsRegex.hasMatch(clean)) return null;
    return clean.length > maxLen ? clean.substring(0, maxLen) : clean;
  }

  static int? _safeDuration(Object? value) {
    if (value is! int) return null;
    if (value < 0 || value > maxDurationSeconds) return null;
    return value;
  }

  static String _safeSourceType(Object? value) {
    if (value is! String) return 'SONG';
    final clean = value.trim().toUpperCase();
    return _validSourceTypeRegex.hasMatch(clean) ? clean : 'SONG';
  }

  Future<void> importSyncJson(String rawJson) async {
    if (rawJson.length > maxSyncJsonBytes ||
        utf8.encode(rawJson).length > maxSyncJsonBytes) {
      throw ArgumentError('JSON verisi izin verilen boyut sınırını (5 MiB) aşıyor.');
    }
    final decoded = jsonDecode(rawJson);
    if (decoded is! Map) {
      throw ArgumentError('Geçersiz JSON formatı');
    }
    await mergeSyncSnapshot(Map<String, dynamic>.from(decoded));
  }

  Future<void> mergeSyncSnapshot(Map<String, dynamic> data) async {
    final db = await _database();
    final now = DateTime.now().millisecondsSinceEpoch;

    await db.transaction((txn) async {
      final rawFavs = data['favorites'];
      if (rawFavs is List) {
        var favCount = 0;
        for (final raw in rawFavs) {
          if (favCount >= maxSyncFavorites) break;
          if (raw is! Map) continue;
          final vid = _safeVideoId(raw['videoId']);
          final title = _safeText(raw['title']);
          final artist = _safeText(raw['artist']);
          if (vid == null || title == null || artist == null) continue;
          favCount++;
          await txn.insert(
            'favorites',
            {
              'videoId': vid,
              'title': title,
              'artist': artist,
              'durationSeconds': _safeDuration(raw['durationSeconds']),
              'sourceType': _safeSourceType(raw['sourceType']),
              'addedAt': now,
            },
            conflictAlgorithm: ConflictAlgorithm.ignore,
          );
        }
      }

      final rawArtists = data['followedArtists'];
      if (rawArtists is List) {
        var artistCount = 0;
        for (final raw in rawArtists) {
          if (artistCount >= maxSyncArtists) break;
          if (raw is! Map) continue;
          final aid = _safeId(raw['artistId']);
          final name = _safeText(raw['name']);
          if (aid == null || name == null) continue;
          artistCount++;
          await txn.insert(
            'followed_artists',
            {
              'artistId': aid,
              'name': name,
              'followedAt': now,
            },
            conflictAlgorithm: ConflictAlgorithm.ignore,
          );
        }
      }

      final rawBlocked = data['blockedArtists'];
      if (rawBlocked is List) {
        var blockedCount = 0;
        for (final raw in rawBlocked) {
          if (blockedCount >= maxSyncBlockedArtists) break;
          if (raw is! Map) continue;
          final name = _safeText(raw['name']);
          if (name == null) continue;
          final aid = _safeId(raw['artistId']);
          final keyRaw = _safeText(raw['artistKey'], maxLen: maxArtistKeyLength);
          final finalKey = (keyRaw != null && keyRaw.isNotEmpty)
              ? keyRaw
              : BlockedArtist.buildKey(artistId: aid, name: name);
          blockedCount++;
          await txn.insert(
            'blocked_artists',
            {
              'artistKey': finalKey,
              'artistId': aid,
              'name': name,
              'blockedAt': now,
            },
            conflictAlgorithm: ConflictAlgorithm.ignore,
          );
        }
      }

      final rawPlaylists = data['playlists'];
      if (rawPlaylists is List) {
        var playlistCount = 0;
        var totalTracks = 0;
        for (final raw in rawPlaylists) {
          if (playlistCount >= maxSyncPlaylists ||
              totalTracks >= maxSyncTotalTracks) {
            break;
          }
          if (raw is! Map) continue;
          final plName = _safeText(raw['name']);
          if (plName == null) continue;
          playlistCount++;

          final existing = await txn.query(
            'playlists',
            columns: ['id'],
            where: 'LOWER(name) = LOWER(?)',
            whereArgs: [plName],
            limit: 1,
          );
          final int plId;
          if (existing.isNotEmpty) {
            plId = existing.first['id'] as int;
          } else {
            plId = await txn.insert('playlists', {
              'name': plName,
              'createdAt': now,
            });
          }

          final tracks = raw['tracks'];
          if (tracks is! List) continue;
          var plTrackCount = 0;
          for (final tRaw in tracks) {
            if (plTrackCount >= maxSyncTracksPerPlaylist ||
                totalTracks >= maxSyncTotalTracks) {
              break;
            }
            if (tRaw is! Map) continue;
            final vid = _safeVideoId(tRaw['videoId']);
            final title = _safeText(tRaw['title']);
            final artist = _safeText(tRaw['artist']);
            if (vid == null || title == null || artist == null) continue;
            plTrackCount++;
            totalTracks++;
            await txn.insert(
              'playlist_tracks',
              {
                'playlistId': plId,
                'videoId': vid,
                'title': title,
                'artist': artist,
                'durationSeconds': _safeDuration(tRaw['durationSeconds']),
                'sourceType': _safeSourceType(tRaw['sourceType']),
                'addedAt': now,
              },
              conflictAlgorithm: ConflictAlgorithm.ignore,
            );
          }
        }
      }
    });
  }

  Future<void> close() async {
    await _db?.close();
    _db = null;
  }
}

/// Platform channel wrapper for non-sensitive on-device library backups stored
/// in `Downloads/YTM_Terminal/ytm_library_backup.json` on Android (API 29+).
///
/// Only library metadata (favorites, followed/blocked artists, playlists) may
/// be passed here — never tokens, credentials, or secrets. Enforces a 5 MiB
/// UTF-8 cap on both write and read.
class DeviceBackupService {
  static const String channelName = 'com.ytmterminal/backup';
  static const int maxBackupBytes = LocalStore.maxSyncJsonBytes;
  static const MethodChannel _channel = MethodChannel(channelName);

  static bool get isSupported => Platform.isAndroid;

  static Future<bool> saveLibraryBackup(String jsonText) async {
    if (!isSupported) return false;
    if (jsonText.length > maxBackupBytes ||
        utf8.encode(jsonText).length > maxBackupBytes) {
      return false;
    }
    try {
      final ok = await _channel.invokeMethod<bool>(
        'saveLibraryBackup',
        {'jsonText': jsonText},
      );
      return ok ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    } catch (_) {
      return false;
    }
  }

  static Future<String?> readLibraryBackup() async {
    if (!isSupported) return null;
    try {
      final raw = await _channel.invokeMethod<String>('readLibraryBackup');
      if (raw == null || raw.isEmpty) return null;
      if (raw.length > maxBackupBytes ||
          utf8.encode(raw).length > maxBackupBytes) {
        return null;
      }
      return raw;
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    } catch (_) {
      return null;
    }
  }

  static Future<bool> hasLibraryBackup() async {
    if (!isSupported) return false;
    try {
      final exists = await _channel.invokeMethod<bool>('hasLibraryBackup');
      return exists ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    } catch (_) {
      return false;
    }
  }

  static Future<String?> pickAndReadLibraryBackup() async {
    if (!isSupported) return null;
    try {
      final raw = await _channel.invokeMethod<String>('pickLibraryBackup');
      if (raw == null || raw.isEmpty) return null;
      if (raw.length > maxBackupBytes ||
          utf8.encode(raw).length > maxBackupBytes) {
        return null;
      }
      return raw;
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    } catch (_) {
      return null;
    }
  }
}
