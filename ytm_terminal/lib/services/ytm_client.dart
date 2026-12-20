import 'dart:convert';
import 'dart:io';

import 'package:dart_ytmusic_api/dart_ytmusic_api.dart';
import 'package:http/http.dart' as http;
import 'package:youtube_explode_dart/youtube_explode_dart.dart';

import '../models/track.dart';
import 'local_store.dart';

class ArtistProfile {
  final String artistId;
  final String name;
  final List<Track> latestTracks;
  final List<Track> popularTracks;
  final List<Track> allTracks;

  const ArtistProfile({
    required this.artistId,
    required this.name,
    required this.latestTracks,
    required this.popularTracks,
    required this.allTracks,
  });
}

class DiscoverArtist {
  final String artistId;
  final String name;
  final String subtitle;

  const DiscoverArtist({
    required this.artistId,
    required this.name,
    this.subtitle = '',
  });

  FollowedArtist toFollowedArtist() =>
      FollowedArtist(artistId: artistId, name: name);
}

class DiscoverFeed {
  final String activeGenre;
  final List<Track> trendingTracks;
  final List<Track> newTracks;
  final List<DiscoverArtist> artists;

  const DiscoverFeed({
    required this.activeGenre,
    required this.trendingTracks,
    required this.newTracks,
    required this.artists,
  });
}

/// Client for searching YouTube/YouTube Music, fetching recommendations,
/// discovering new songs & artists, and resolving similar ("Up Next") tracks
/// without requiring login.
class YtmClient {
  static const List<String> discoverGenres = <String>[
    'Tümü',
    'Türkçe Pop',
    'Türkçe Rap',
    'Türkçe Rock',
    'Alternatif',
    'Elektronik',
    'Akustik',
    'Global Hit',
    'Chill',
  ];

  static const Map<String, ({String songQuery, String artistQuery})>
      _genreQueries = <String, ({String songQuery, String artistQuery})>{
    'Türkçe Pop': (
      songQuery: 'yeni türkçe pop şarkılar 2026',
      artistQuery: 'türkçe pop sanatçıları',
    ),
    'Türkçe Rap': (
      songQuery: 'yeni türkçe rap şarkılar 2026',
      artistQuery: 'türkçe rap sanatçıları',
    ),
    'Türkçe Rock': (
      songQuery: 'yeni türkçe rock şarkılar',
      artistQuery: 'türkçe rock grupları',
    ),
    'Alternatif': (
      songQuery: 'türkçe alternatif indie yeni şarkılar',
      artistQuery: 'türkçe alternatif sanatçılar',
    ),
    'Elektronik': (
      songQuery: 'new electronic dance music 2026',
      artistQuery: 'electronic music artists',
    ),
    'Akustik': (
      songQuery: 'türkçe akustik canlı şarkılar',
      artistQuery: 'türkçe akustik sanatçılar',
    ),
    'Global Hit': (
      songQuery: 'global top hits 2026',
      artistQuery: 'top pop artists 2026',
    ),
    'Chill': (
      songQuery: 'chill indie lofi mix 2026',
      artistQuery: 'indie chill artists',
    ),
  };

  final YTMusic _ytm = YTMusic();
  final YoutubeExplode _yt = YoutubeExplode();
  final http.Client _httpClient;
  final bool _ownsHttpClient;
  Future<void>? _initFuture;

  YtmClient({http.Client? httpClient})
      : _httpClient = httpClient ?? http.Client(),
        _ownsHttpClient = httpClient == null;

  Future<void> ensureInitialized() async {
    try {
      _initFuture ??= _ytm.initialize().then((_) {});
      await _initFuture;
    } catch (_) {
      _initFuture = null;
      rethrow;
    }
  }

  /// Searches YouTube Music songs first, and optionally includes YouTube videos.
  Future<List<Track>> search(String query, {bool includeVideos = true}) async {
    final trimmed = query.trim();
    if (trimmed.isEmpty) return const [];

    final results = <Track>[];
    final seenIds = <String>{};

    try {
      await ensureInitialized();
      final songs = await _ytm.searchSongs(trimmed);
      for (final s in songs) {
        if (seenIds.add(s.videoId)) {
          results.add(Track(
            videoId: s.videoId,
            title: s.name,
            artist: s.artist.name,
            artistId: s.artist.artistId,
            durationSeconds: s.duration,
            sourceType: 'SONG',
          ));
        }
      }
    } catch (_) {
      // Fall back to standard YouTube search below if YTMusic endpoint fails.
    }

    if (includeVideos && results.length < 15) {
      try {
        final videos = await _yt.search.search(trimmed);
        for (final v in videos) {
          final id = v.id.value;
          if (seenIds.add(id)) {
            results.add(Track(
              videoId: id,
              title: v.title,
              artist: v.author,
              durationSeconds: v.duration?.inSeconds,
              sourceType: 'VIDEO',
            ));
          }
          if (results.length >= 25) break;
        }
      } catch (_) {
        // Ignore fallback failure if primary results already exist.
      }
    }

    return results;
  }

  /// Fetches similar tracks ("Up Next" / Radio) for [videoId].
  Future<List<Track>> getSimilarTracks(String videoId) async {
    try {
      await ensureInitialized();
      final upNext = await _ytm.getUpNexts(videoId);
      return upNext
          .where((u) => u.videoId != videoId)
          .map((u) => Track(
                videoId: u.videoId,
                title: u.title,
                artist: u.artists.name,
                artistId: u.artists.artistId,
                durationSeconds: u.duration > 0 ? u.duration : null,
                sourceType: u.type,
              ))
          .toList();
    } catch (_) {
      return const [];
    }
  }

  static const List<String> _fallbackDiscoveryQueries = <String>[
    'yeni türkçe şarkılar 2026',
    'türkçe hit şarkılar',
    'global top hits 2026',
  ];

  Future<Map<String, dynamic>?> _browseMusic(String browseId) async {
    try {
      final uri = Uri.parse(
        'https://music.youtube.com/youtubei/v1/browse?prettyPrint=false',
      );
      final body = jsonEncode(<String, Object>{
        'context': <String, Object>{
          'client': <String, Object>{
            'clientName': 'WEB_REMIX',
            'clientVersion': '1.20260707.12.00',
            'hl': 'tr',
            'gl': 'TR',
          },
        },
        'browseId': browseId,
      });
      final resp = await _httpClient
          .post(
            uri,
            headers: const <String, String>{
              HttpHeaders.contentTypeHeader: 'application/json',
              'Origin': 'https://music.youtube.com',
              HttpHeaders.refererHeader: 'https://music.youtube.com/',
              HttpHeaders.userAgentHeader:
                  'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36',
            },
            body: body,
          )
          .timeout(const Duration(seconds: 10));
      if (resp.statusCode != HttpStatus.ok) return null;
      final decoded = jsonDecode(resp.body);
      return decoded is Map<String, dynamic> ? decoded : null;
    } catch (_) {
      return null;
    }
  }

  static String _runsText(dynamic runsObj) {
    if (runsObj is! Map) return '';
    final runs = runsObj['runs'];
    if (runs is! List) return '';
    final buf = StringBuffer();
    for (final r in runs) {
      if (r is Map && r['text'] is String) {
        buf.write(r['text'] as String);
      }
    }
    return buf.toString().trim();
  }

  static String _cleanExploreArtist(String subtitle) {
    final cleaned = subtitle.trim();
    if (cleaned.isEmpty) return 'Bilinmeyen Sanatçı';
    final parts = cleaned.split('•');
    return parts.first.trim().isEmpty ? cleaned : parts.first.trim();
  }

  static List<dynamic> _extractCarouselSections(Map<String, dynamic> data) {
    final contents = data['contents'];
    if (contents is! Map) return const [];
    final single = contents['singleColumnBrowseResultsRenderer'];
    if (single is! Map) return const [];
    final tabs = single['tabs'];
    if (tabs is! List || tabs.isEmpty) return const [];
    final firstTab = tabs.first;
    if (firstTab is! Map) return const [];
    final tabRenderer = firstTab['tabRenderer'];
    if (tabRenderer is! Map) return const [];
    final content = tabRenderer['content'];
    if (content is! Map) return const [];
    final sectionList = content['sectionListRenderer'];
    if (sectionList is! Map) return const [];
    final sections = sectionList['contents'];
    return sections is List ? sections : const [];
  }

  /// Parses `Trend` and `Yeni müzik videoları` tracks from a `FEmusic_explore` payload.
  static ({List<Track> trending, List<Track> fresh}) parseExploreTracks(
    Map<String, dynamic> data,
  ) {
    final trending = <Track>[];
    final fresh = <Track>[];
    final seenTrend = <String>{};
    final seenFresh = <String>{};

    for (final section in _extractCarouselSections(data)) {
      if (section is! Map || section['musicCarouselShelfRenderer'] is! Map) {
        continue;
      }
      final shelf = section['musicCarouselShelfRenderer'] as Map;
      final header = shelf['header'];
      final headerRenderer = header is Map
          ? header['musicCarouselShelfBasicHeaderRenderer']
          : null;
      final title = (headerRenderer is Map
              ? _runsText(headerRenderer['title'])
              : '')
          .toLowerCase();
      final items = shelf['contents'];
      if (items is! List) continue;

      final isTrend = title.contains('trend');
      final isFresh = title.contains('yeni') && !title.contains('ruh');

      if (!isTrend && !isFresh) continue;

      for (final item in items) {
        if (item is! Map) continue;
        Track? track;

        if (item['musicResponsiveListItemRenderer'] is Map) {
          final r = item['musicResponsiveListItemRenderer'] as Map;
          final pData = r['playlistItemData'];
          final videoId = pData is Map ? pData['videoId'] as String? : null;
          if (videoId == null || videoId.isEmpty) continue;
          final flex = r['flexColumns'];
          final cols = flex is List ? flex : const [];
          final trackTitle = cols.isNotEmpty && cols[0] is Map
              ? _runsText(
                  (cols[0] as Map)['musicResponsiveListItemFlexColumnRenderer']
                      ?['text'],
                )
              : '';
          final sub = cols.length > 1 && cols[1] is Map
              ? _runsText(
                  (cols[1] as Map)['musicResponsiveListItemFlexColumnRenderer']
                      ?['text'],
                )
              : '';
          if (trackTitle.isEmpty) continue;
          track = Track(
            videoId: videoId,
            title: trackTitle,
            artist: _cleanExploreArtist(sub),
            sourceType: isTrend ? 'TREND' : 'NEW',
          );
        } else if (item['musicTwoRowItemRenderer'] is Map) {
          final r = item['musicTwoRowItemRenderer'] as Map;
          final nav = r['navigationEndpoint'];
          final watch = nav is Map ? nav['watchEndpoint'] : null;
          final videoId = watch is Map ? watch['videoId'] as String? : null;
          if (videoId == null || videoId.isEmpty) continue;
          final trackTitle = _runsText(r['title']);
          final sub = _runsText(r['subtitle']);
          if (trackTitle.isEmpty) continue;
          track = Track(
            videoId: videoId,
            title: trackTitle,
            artist: _cleanExploreArtist(sub),
            sourceType: isFresh ? 'NEW' : 'TREND',
          );
        }

        if (track == null) continue;
        if (isTrend && seenTrend.add(track.videoId)) {
          trending.add(track);
        } else if (isFresh && seenFresh.add(track.videoId)) {
          fresh.add(track);
        }
      }
    }
    return (trending: trending, fresh: fresh);
  }

  /// Parses popular/trending artists from a `FEmusic_charts` payload.
  static List<DiscoverArtist> parseChartArtists(Map<String, dynamic> data) {
    final artists = <DiscoverArtist>[];
    final seen = <String>{};

    for (final section in _extractCarouselSections(data)) {
      if (section is! Map || section['musicCarouselShelfRenderer'] is! Map) {
        continue;
      }
      final shelf = section['musicCarouselShelfRenderer'] as Map;
      final items = shelf['contents'];
      if (items is! List) continue;

      for (final item in items) {
        if (item is! Map || item['musicResponsiveListItemRenderer'] is! Map) {
          continue;
        }
        final r = item['musicResponsiveListItemRenderer'] as Map;
        final nav = r['navigationEndpoint'];
        final browse = nav is Map ? nav['browseEndpoint'] : null;
        final artistId = browse is Map ? browse['browseId'] as String? : null;
        if (artistId == null ||
            artistId.isEmpty ||
            !artistId.startsWith('UC')) {
          continue;
        }
        final flex = r['flexColumns'];
        final cols = flex is List ? flex : const [];
        final name = cols.isNotEmpty && cols[0] is Map
            ? _runsText(
                (cols[0] as Map)['musicResponsiveListItemFlexColumnRenderer']
                    ?['text'],
              )
            : '';
        final subtitle = cols.length > 1 && cols[1] is Map
            ? _runsText(
                (cols[1] as Map)['musicResponsiveListItemFlexColumnRenderer']
                    ?['text'],
              )
            : '';
        if (name.isEmpty || !seen.add(artistId)) continue;
        artists.add(DiscoverArtist(
          artistId: artistId,
          name: name,
          subtitle: subtitle,
        ));
      }
    }
    return artists;
  }

  /// Fetches live discovery feed with trending songs, new releases, and artists.
  /// When [genre] is a specific category (e.g. `Türkçe Pop`, `Türkçe Rock`),
  /// fetches fresh songs and artists tailored to that genre.
  Future<DiscoverFeed> getDiscoverFeed({String genre = 'Tümü'}) async {
    final selected = genre.trim().isEmpty ? 'Tümü' : genre.trim();
    final genreCfg = _genreQueries[selected];

    if (genreCfg != null) {
      final songsFuture = search(genreCfg.songQuery, includeVideos: false);
      final artistsFuture = searchArtists(genreCfg.artistQuery);
      final songs = await songsFuture;
      final foundArtists = await artistsFuture;
      final split = songs.length > 6 ? 6 : (songs.length ~/ 2);
      final fresh = songs.take(split).toList();
      final trending =
          songs.length > split ? songs.sublist(split) : songs;
      return DiscoverFeed(
        activeGenre: selected,
        trendingTracks: trending,
        newTracks: fresh,
        artists: foundArtists
            .take(15)
            .map(
              (a) => DiscoverArtist(
                artistId: a.artistId,
                name: a.name,
                subtitle: selected,
              ),
            )
            .toList(),
      );
    }

    final exploreFuture = _browseMusic('FEmusic_explore');
    final chartsFuture = _browseMusic('FEmusic_charts');
    final exploreData = await exploreFuture;
    final chartsData = await chartsFuture;

    var trending = <Track>[];
    var fresh = <Track>[];
    var artists = <DiscoverArtist>[];

    if (exploreData != null) {
      final parsed = parseExploreTracks(exploreData);
      trending = parsed.trending;
      fresh = parsed.fresh;
    }
    if (chartsData != null) {
      artists = parseChartArtists(chartsData);
    }

    if (trending.isEmpty && fresh.isEmpty) {
      final fallback = await _fetchFallbackHomeRecommendations();
      final split = fallback.length > 8 ? 8 : (fallback.length ~/ 2);
      fresh = fallback.take(split).toList();
      trending = fallback.length > split ? fallback.sublist(split) : fallback;
    } else if (fresh.isEmpty) {
      fresh = await search('yeni türkçe şarkılar 2026', includeVideos: false);
    } else if (trending.isEmpty) {
      trending = fresh;
    }

    if (artists.isEmpty) {
      final fallbackArtists = await searchArtists('türkçe pop sanatçıları');
      artists = fallbackArtists
          .take(15)
          .map(
            (a) => DiscoverArtist(
              artistId: a.artistId,
              name: a.name,
              subtitle: 'Popüler Sanatçı',
            ),
          )
          .toList();
    }

    return DiscoverFeed(
      activeGenre: 'Tümü',
      trendingTracks: trending.take(25).toList(),
      newTracks: fresh.take(20).toList(),
      artists: artists.take(25).toList(),
    );
  }

  /// Fetches live YouTube Music trending & home recommendations, falling back
  /// to contemporary song queries when anonymous sections return empty.
  Future<List<Track>> getHomeRecommendations() async {
    final tracks = <Track>[];
    final seen = <String>{};

    final explore = await _browseMusic('FEmusic_explore');
    if (explore != null) {
      final parsed = parseExploreTracks(explore);
      for (final t in [...parsed.trending, ...parsed.fresh]) {
        if (seen.add(t.videoId)) tracks.add(t);
        if (tracks.length >= 25) return tracks;
      }
    }

    try {
      await ensureInitialized();
      final sections = await _ytm.getHomeSections();

      for (final section in sections) {
        for (final item in section.contents) {
          final track = _tryParseDynamicTrack(item);
          if (track != null && seen.add(track.videoId)) {
            tracks.add(track);
          }
          if (tracks.length >= 30) return tracks;
        }
      }
    } catch (_) {
      // Fall through to search-based discovery fallback below.
    }

    if (tracks.isNotEmpty) {
      return tracks;
    }

    return _fetchFallbackHomeRecommendations();
  }

  Future<List<Track>> _fetchFallbackHomeRecommendations() async {
    final tracks = <Track>[];
    final seen = <String>{};

    try {
      await ensureInitialized();
      for (final query in _fallbackDiscoveryQueries) {
        try {
          final songs = await _ytm.searchSongs(query);
          for (final s in songs) {
            if (seen.add(s.videoId)) {
              tracks.add(Track(
                videoId: s.videoId,
                title: s.name,
                artist: s.artist.name,
                artistId: s.artist.artistId,
                durationSeconds: s.duration,
                sourceType: 'SONG',
              ));
            }
            if (tracks.length >= 25) return tracks;
          }
        } catch (_) {
          // Try next fallback query.
        }
      }
    } catch (_) {
      // Fall back to standard YouTube search below if YTMusic init fails.
    }

    if (tracks.isEmpty) {
      try {
        final videos = await _yt.search.search(_fallbackDiscoveryQueries.first);
        for (final v in videos) {
          final id = v.id.value;
          if (seen.add(id)) {
            tracks.add(Track(
              videoId: id,
              title: v.title,
              artist: v.author,
              durationSeconds: v.duration?.inSeconds,
              sourceType: 'VIDEO',
            ));
          }
          if (tracks.length >= 25) break;
        }
      } catch (_) {}
    }

    return tracks;
  }

  Track? _tryParseDynamicTrack(dynamic item) {
    if (item is SongDetailed) {
      return Track(
        videoId: item.videoId,
        title: item.name,
        artist: item.artist.name,
        durationSeconds: item.duration,
        sourceType: 'SONG',
      );
    }
    if (item is VideoDetailed) {
      return Track(
        videoId: item.videoId,
        title: item.name,
        artist: item.artist.name,
        durationSeconds: item.duration,
        sourceType: 'VIDEO',
      );
    }
    if (item is Map<String, dynamic>) {
      final videoId = item['videoId'] as String?;
      final name = (item['name'] ?? item['title']) as String?;
      if (videoId == null || name == null) return null;
      final artistObj = item['artist'] ?? item['artists'];
      String artistName = 'Unknown';
      if (artistObj is Map && artistObj['name'] is String) {
        artistName = artistObj['name'] as String;
      } else if (artistObj is List && artistObj.isNotEmpty) {
        final first = artistObj.first;
        if (first is Map && first['name'] is String) {
          artistName = first['name'] as String;
        }
      }
      return Track(
        videoId: videoId,
        title: name,
        artist: artistName,
        durationSeconds: item['duration'] as int?,
        sourceType: (item['type'] as String?) ?? 'SONG',
      );
    }
    return null;
  }

  /// Searches YouTube Music artists by name.
  Future<List<FollowedArtist>> searchArtists(String query) async {
    final q = query.trim();
    if (q.isEmpty) return const [];
    try {
      await ensureInitialized();
      final artists = await _ytm.searchArtists(q);
      return artists
          .map((a) => FollowedArtist(artistId: a.artistId, name: a.name))
          .toList();
    } catch (_) {
      return const [];
    }
  }

  /// Resolves an artist's browse/channel ID from their display name.
  Future<FollowedArtist?> resolveArtistByName(String artistName) async {
    final results = await searchArtists(artistName);
    if (results.isEmpty) return null;
    return results.first;
  }

  /// Fetches the latest singles and top songs for [artistId].
  Future<List<Track>> getArtistLatestTracks(
    String artistId, {
    String? artistName,
    int maxTracks = 8,
  }) async {
    try {
      await ensureInitialized();
      final artist = await _ytm.getArtist(artistId);
      final tracks = <Track>[];
      final seen = <String>{};

      // Prioritize newest singles/EPs first.
      for (final single in artist.topSingles.take(2)) {
        try {
          final album = await _ytm.getAlbum(single.albumId);
          for (final s in album.songs) {
            if (seen.add(s.videoId)) {
              tracks.add(Track(
                videoId: s.videoId,
                title: s.name,
                artist: s.artist.name.isNotEmpty
                    ? s.artist.name
                    : (artistName ?? artist.name),
                artistId: artistId,
                durationSeconds: s.duration,
                sourceType: single.year != null ? '${single.year}' : 'SINGLE',
              ));
            }
            if (tracks.length >= maxTracks) return tracks;
          }
        } catch (_) {
          // Ignore single album parse failure and continue to topSongs.
        }
      }

      for (final s in artist.topSongs) {
        if (seen.add(s.videoId)) {
          tracks.add(Track(
            videoId: s.videoId,
            title: s.name,
            artist: s.artist.name.isNotEmpty
                ? s.artist.name
                : (artistName ?? artist.name),
            artistId: artistId,
            durationSeconds: s.duration,
            sourceType: 'SONG',
          ));
        }
        if (tracks.length >= maxTracks) break;
      }
      return tracks;
    } catch (_) {
      return const [];
    }
  }

  /// Fetches full artist profile with latest singles, popular songs, and all songs.
  Future<ArtistProfile> getArtistProfile(
    String artistId, {
    String? artistName,
  }) async {
    await ensureInitialized();
    final artist = await _ytm.getArtist(artistId);
    final displayName =
        (artistName != null && artistName.isNotEmpty) ? artistName : artist.name;

    final latest = <Track>[];
    final latestSeen = <String>{};
    for (final single in artist.topSingles.take(4)) {
      try {
        final album = await _ytm.getAlbum(single.albumId);
        for (final s in album.songs) {
          if (latestSeen.add(s.videoId)) {
            latest.add(Track(
              videoId: s.videoId,
              title: s.name,
              artist: s.artist.name.isNotEmpty ? s.artist.name : displayName,
              artistId: artistId,
              durationSeconds: s.duration,
              sourceType: single.year != null ? '${single.year}' : 'SINGLE',
            ));
          }
        }
      } catch (_) {
        // Skip failed single album fetch.
      }
    }

    final popular = artist.topSongs
        .map((s) => Track(
              videoId: s.videoId,
              title: s.name,
              artist: s.artist.name.isNotEmpty ? s.artist.name : displayName,
              artistId: artistId,
              durationSeconds: s.duration,
              sourceType: 'POPULAR',
            ))
        .toList();

    List<Track> all = const [];
    try {
      final songs = await _ytm.getArtistSongs(artistId);
      all = songs
          .map((s) => Track(
                videoId: s.videoId,
                title: s.name,
                artist: s.artist.name.isNotEmpty ? s.artist.name : displayName,
                artistId: artistId,
                durationSeconds: s.duration,
                sourceType: 'SONG',
              ))
          .toList();
    } catch (_) {
      all = popular;
    }
    if (all.isEmpty) {
      all = popular;
    }

    return ArtistProfile(
      artistId: artistId,
      name: displayName,
      latestTracks: latest,
      popularTracks: popular,
      allTracks: all,
    );
  }

  void dispose() {
    if (_ownsHttpClient) {
      _httpClient.close();
    }
    _yt.close();
  }
}
