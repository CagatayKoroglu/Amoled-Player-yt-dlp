import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:ytm_terminal/models/track.dart';
import 'package:ytm_terminal/screens/terminal_player_screen.dart';
import 'package:ytm_terminal/services/audio_cache_service.dart';
import 'package:ytm_terminal/services/google_sync_service.dart';
import 'package:ytm_terminal/services/local_store.dart';
import 'package:ytm_terminal/services/lyrics_service.dart';
import 'package:ytm_terminal/services/player_controller.dart';
import 'package:ytm_terminal/services/sponsorblock_service.dart';
import 'package:ytm_terminal/services/stream_service.dart';
import 'package:ytm_terminal/services/update_service.dart';
import 'package:ytm_terminal/services/ytm_client.dart';
import 'package:ytm_terminal/theme/terminal_theme.dart';

class FakePlayerController extends ChangeNotifier implements PlayerController {
  @override
  YtmClient get ytmClient => throw UnimplementedError();

  @override
  StreamService get streamService => throw UnimplementedError();

  @override
  LocalStore get localStore => throw UnimplementedError();

  @override
  GoogleSyncService get googleSyncService => throw UnimplementedError();

  UpdateService _updateService = const UpdateService();

  @override
  UpdateService get updateService => _updateService;
  set updateService(UpdateService value) => _updateService = value;

  @override
  SponsorBlockService get sponsorBlockService => throw UnimplementedError();

  @override
  AudioCacheService get audioCacheService => throw UnimplementedError();

  @override
  LyricsService get lyricsService => throw UnimplementedError();

  List<Track> _queue = [];
  int _currentIndex = -1;
  List<Track> _recommendations = [];
  List<Track> _discoverTrending = [];
  List<Track> _discoverNewReleases = [];
  List<DiscoverArtist> _discoverArtists = [];
  String _activeDiscoverGenre = 'Tümü';
  final bool _isLoadingDiscover = false;
  final List<Track> _searchResults = [];
  final List<Track> _favorites = [];
  final List<Track> _history = [];
  List<UserPlaylist> _playlists = [];
  List<FollowedArtist> _followedArtists = [];
  List<Track> _followedLatestTracks = [];
  final List<BlockedArtist> _blockedArtists = [];
  Duration _position = Duration.zero;
  final ValueNotifier<Duration> _positionNotifier =
      ValueNotifier<Duration>(Duration.zero);
  Duration _duration = Duration.zero;
  bool _isPlaying = false;
  final bool _isBuffering = false;
  final bool _isLoadingList = false;
  bool _autoRadio = true;
  bool _lowDataMode = false;
  RepeatMode _repeatMode = RepeatMode.off;
  bool _loudnessNormalizationEnabled = true;
  double? _currentLoudnessDb;
  bool _sleepTimerEndOfTrack = false;
  final ValueNotifier<Duration?> _sleepTimerRemainingNotifier =
      ValueNotifier<Duration?>(null);
  SponsorBlockMode _sponsorBlockMode = SponsorBlockMode.prompt;
  final ValueNotifier<SkipSegment?> _activeSkipSegmentNotifier =
      ValueNotifier<SkipSegment?>(null);
  final Set<String> _dismissedOrSkippedUuids = <String>{};
  int _audioCacheMaxMb = PlayerController.defaultAudioCacheMaxMb;
  int _audioCacheBytes = 0;
  bool _isCurrentTrackCached = false;
  bool _isCachingCurrentTrack = false;
  final double _cacheDownloadProgress = 0.0;
  LyricsResult? stubLyricsResult;
  Object? stubLyricsError;
  int fetchLyricsCalls = 0;
  int cacheCurrentTrackCalls = 0;
  int clearAudioCacheCalls = 0;
  int skipSegmentCalls = 0;
  int dismissSegmentCalls = 0;
  String? _statusMessage;
  String? _currentAudioQualityLabel;
  UpdateInfo? _availableUpdate;
  GoogleSyncStatus? _googleSyncStatus;
  bool _hasPendingBackupRestore = false;
  bool _autoBackupAvailable = false;

  Duration? lastSeek;
  Track? lastPlayedTrack;
  List<Track>? lastPlayedFromList;
  int playTrackCalls = 0;
  int playShuffledCalls = 0;
  String? lastShuffleLabel;
  int playArtistShuffledCalls = 0;
  String? lastShuffleArtistName;
  int shuffleQueueCalls = 0;
  ArtistProfile? stubArtistProfile;
  int deleteCalls = 0;
  int retryCalls = 0;
  int googleSyncCalls = 0;
  int googleDisconnectCalls = 0;
  int backupLibraryCalls = 0;
  int restoreLibraryCalls = 0;
  int safRestoreCalls = 0;
  int playVideoIdCalls = 0;
  String? lastPlayedVideoId;
  int dismissBackupBannerCalls = 0;
  int stubRestoreCount = 3;
  Future<void> Function()? onBackupLibrary;
  int _nextPlaylistId = 1;
  final Map<int, List<Track>> _playlistTracks = {};
  final Map<String, String> savedPrefs = {};

  @override
  List<Track> get queue => List.unmodifiable(_queue);
  @override
  int get currentIndex => _currentIndex;
  @override
  Track? get currentTrack =>
      (_currentIndex >= 0 && _currentIndex < _queue.length)
          ? _queue[_currentIndex]
          : null;
  @override
  List<Track> get recommendations => List.unmodifiable(_recommendations);
  @override
  List<Track> get discoverTrending => List.unmodifiable(_discoverTrending);
  @override
  List<Track> get discoverNewReleases =>
      List.unmodifiable(_discoverNewReleases);
  @override
  List<DiscoverArtist> get discoverArtists =>
      List.unmodifiable(_discoverArtists);
  @override
  String get activeDiscoverGenre => _activeDiscoverGenre;
  @override
  bool get isLoadingDiscover => _isLoadingDiscover;
  @override
  Future<void> loadDiscoverFeed({
    String? genre,
    bool forceRefresh = false,
  }) async {
    if (genre != null && genre.trim().isNotEmpty) {
      _activeDiscoverGenre = genre.trim();
      notifyListeners();
    }
  }
  @override
  List<Track> get searchResults => List.unmodifiable(_searchResults);
  @override
  List<FollowedArtist> get searchArtistsResults => const [];
  @override
  List<Track> get favorites => List.unmodifiable(_favorites);
  @override
  List<Track> get history => List.unmodifiable(_history);
  @override
  List<UserPlaylist> get playlists => List.unmodifiable(_playlists);
  @override
  List<FollowedArtist> get followedArtists =>
      List.unmodifiable(_followedArtists);
  @override
  List<BlockedArtist> get blockedArtists => List.unmodifiable(_blockedArtists);
  @override
  bool isArtistBlocked({String? artistId, required String artistName}) =>
      _blockedArtists.any(
        (b) => b.matches(trackArtistId: artistId, trackArtistName: artistName),
      );
  @override
  bool isTrackBlocked(Track track) =>
      isArtistBlocked(artistId: track.artistId, artistName: track.artist);
  @override
  Future<BlockedArtist> blockArtist({
    String? artistId,
    required String artistName,
  }) async {
    final b = BlockedArtist(
      artistKey: BlockedArtist.buildKey(artistId: artistId, name: artistName),
      artistId: artistId,
      name: artistName,
    );
    _blockedArtists.removeWhere((e) => e.artistKey == b.artistKey);
    _blockedArtists.add(b);
    notifyListeners();
    return b;
  }
  @override
  Future<void> unblockArtist(BlockedArtist artist) async {
    _blockedArtists.removeWhere((e) => e.artistKey == artist.artistKey);
    notifyListeners();
  }
  @override
  List<Track> get followedLatestTracks =>
      List.unmodifiable(_followedLatestTracks);
  @override
  List<FollowedArtist> get artistSearchResults => const [];
  @override
  bool get isLoadingArtists => false;
  @override
  bool isFollowingArtist(String? artistId, String artistName) => false;
  @override
  Future<bool> toggleFollowArtist({
    String? artistId,
    required String artistName,
  }) async =>
      true;
  @override
  Future<void> followArtist(FollowedArtist artist) async {}
  @override
  Future<void> unfollowArtist(String artistId) async {}
  @override
  Future<void> searchArtists(String query) async {}
  @override
  Future<void> loadFollowedLatestTracks() async {}
  @override
  Future<List<Track>> getArtistTracks(FollowedArtist artist) async => const [];
  @override
  Future<ArtistProfile> getArtistProfile(FollowedArtist artist) async =>
      stubArtistProfile ??
      ArtistProfile(
        artistId: artist.artistId,
        name: artist.name,
        latestTracks: const [],
        popularTracks: const [],
        allTracks: const [],
      );
  @override
  Future<String> syncWithPc(String address, String pin) async =>
      'Senkronizasyon tamamlandı';
  @override
  Future<String?> getSavedPref(String key) async => savedPrefs[key];
  @override
  Future<void> savePref(String key, String value) async {
    savedPrefs[key] = value;
  }

  @override
  Future<String> exportSyncJson() async => '{}';
  @override
  Future<void> importSyncJson(String rawJson) async {}
  bool savedGithubToken = false;

  @override
  Future<bool> hasSavedGithubToken() async => savedGithubToken;
  @override
  Future<String> syncWithGithubGist(String token) async =>
      'Bulut senkronizasyonu tamamlandı';

  @override
  UpdateInfo? get availableUpdate => _availableUpdate;
  @override
  GoogleSyncStatus? get googleSyncStatus => _googleSyncStatus;
  @override
  bool get isGoogleSyncConnected => _googleSyncStatus?.isConnected ?? false;
  @override
  bool get hasPendingBackupRestore => _hasPendingBackupRestore;
  @override
  bool get autoBackupAvailable => _autoBackupAvailable;

  @override
  void dismissPendingBackupRestore() {
    dismissBackupBannerCalls++;
    _hasPendingBackupRestore = false;
    notifyListeners();
  }

  @override
  Future<bool> backupLibraryNow() async {
    backupLibraryCalls++;
    await onBackupLibrary?.call();
    return true;
  }

  @override
  Future<int> restoreLibraryFromDevice() async {
    restoreLibraryCalls++;
    _hasPendingBackupRestore = false;
    notifyListeners();
    return stubRestoreCount;
  }

  @override
  Future<int> restoreLibraryViaFilePicker() async {
    safRestoreCalls++;
    _hasPendingBackupRestore = false;
    notifyListeners();
    return stubRestoreCount;
  }

  @override
  Future<bool> playVideoId(String videoId) async {
    if (!PlayerController.youtubeVideoIdRegex.hasMatch(videoId.trim())) {
      return false;
    }
    playVideoIdCalls++;
    lastPlayedVideoId = videoId.trim();
    return playTrack(
      Track(
        videoId: videoId.trim(),
        title: 'YouTube Parçası',
        artist: 'Bağlantıdan Oynatılıyor',
      ),
    ).then((_) => true);
  }

  @override
  Future<void> checkForUpdatesSilently() async {}

  @override
  Future<GoogleSyncStatus> getGoogleSyncStatus() async =>
      _googleSyncStatus ?? const GoogleSyncStatus(isConnected: false);

  @override
  Future<GoogleSyncStatus> connectGoogleSync({
    required String clientId,
    String? clientSecret,
    String? passphrase,
  }) async {
    _googleSyncStatus = GoogleSyncStatus(
      isConnected: true,
      accountEmail: 'user@example.com',
      clientId: clientId,
      hasClientSecret: clientSecret != null && clientSecret.isNotEmpty,
      hasPassphrase: passphrase != null && passphrase.isNotEmpty,
    );
    notifyListeners();
    return _googleSyncStatus!;
  }

  @override
  Future<String> syncWithGoogle() async {
    googleSyncCalls++;
    _googleSyncStatus = GoogleSyncStatus(
      isConnected: true,
      accountEmail: _googleSyncStatus?.accountEmail ?? 'user@example.com',
      clientId: _googleSyncStatus?.clientId,
      hasClientSecret: _googleSyncStatus?.hasClientSecret ?? false,
      hasPassphrase: _googleSyncStatus?.hasPassphrase ?? false,
      lastSyncedAt: DateTime(2026, 12, 17, 10, 30),
    );
    notifyListeners();
    return 'Google eşitleme tamamlandı';
  }

  @override
  Future<void> disconnectGoogleSync() async {
    googleDisconnectCalls++;
    _googleSyncStatus = const GoogleSyncStatus(isConnected: false);
    notifyListeners();
  }

  @override
  Future<void> retryCurrentTrack() async {
    retryCalls++;
  }

  @override
  Duration get position => _position;
  @override
  ValueListenable<Duration> get positionListenable => _positionNotifier;
  @override
  Duration get duration => _duration;
  @override
  bool get isPlaying => _isPlaying;
  @override
  bool get isBuffering => _isBuffering;
  @override
  bool get isLoadingList => _isLoadingList;
  @override
  bool get autoRadio => _autoRadio;
  @override
  bool get lowDataMode => _lowDataMode;
  @override
  RepeatMode get repeatMode => _repeatMode;
  @override
  bool get loudnessNormalizationEnabled => _loudnessNormalizationEnabled;
  @override
  double? get currentLoudnessDb => _currentLoudnessDb;
  @override
  bool get sleepTimerEndOfTrack => _sleepTimerEndOfTrack;
  @override
  ValueListenable<Duration?> get sleepTimerRemaining =>
      _sleepTimerRemainingNotifier;
  @override
  bool get hasSleepTimer =>
      _sleepTimerEndOfTrack || _sleepTimerRemainingNotifier.value != null;
  @override
  Future<void> setRepeatMode(RepeatMode mode) async {
    _repeatMode = mode;
    notifyListeners();
  }
  @override
  Future<void> cycleRepeatMode() {
    final nextMode = switch (_repeatMode) {
      RepeatMode.off => RepeatMode.all,
      RepeatMode.all => RepeatMode.one,
      RepeatMode.one => RepeatMode.off,
    };
    return setRepeatMode(nextMode);
  }
  @override
  void setSleepTimerMinutes(int minutes) {
    _sleepTimerEndOfTrack = false;
    _sleepTimerRemainingNotifier.value =
        minutes > 0 ? Duration(minutes: minutes) : null;
    notifyListeners();
  }
  @override
  void setSleepTimerEndOfTrack() {
    _sleepTimerEndOfTrack = true;
    _sleepTimerRemainingNotifier.value = null;
    notifyListeners();
  }
  @override
  void cancelSleepTimer() {
    _sleepTimerEndOfTrack = false;
    _sleepTimerRemainingNotifier.value = null;
    notifyListeners();
  }
  @override
  Future<void> setLoudnessNormalizationEnabled(bool enabled) async {
    _loudnessNormalizationEnabled = enabled;
    notifyListeners();
  }
  @override
  Future<void> toggleLoudnessNormalization() =>
      setLoudnessNormalizationEnabled(!_loudnessNormalizationEnabled);
  @override
  SponsorBlockMode get sponsorBlockMode => _sponsorBlockMode;
  @override
  ValueListenable<SkipSegment?> get activeSkipSegment =>
      _activeSkipSegmentNotifier;
  void setActiveSkipSegment(SkipSegment? seg) {
    _activeSkipSegmentNotifier.value = seg;
  }
  @override
  void debugHandlePosition(Duration pos) {
    _position = pos;
    _positionNotifier.value = pos;
  }
  @override
  Future<void> setSponsorBlockMode(SponsorBlockMode mode) async {
    _sponsorBlockMode = mode;
    if (mode == SponsorBlockMode.off) {
      _activeSkipSegmentNotifier.value = null;
    }
    notifyListeners();
  }
  @override
  Future<void> cycleSponsorBlockMode() {
    final next = switch (_sponsorBlockMode) {
      SponsorBlockMode.off => SponsorBlockMode.prompt,
      SponsorBlockMode.prompt => SponsorBlockMode.auto,
      SponsorBlockMode.auto => SponsorBlockMode.off,
    };
    return setSponsorBlockMode(next);
  }
  @override
  Future<void> skipActiveSegment() async {
    final seg = _activeSkipSegmentNotifier.value;
    if (seg == null) return;
    skipSegmentCalls++;
    _dismissedOrSkippedUuids.add(seg.uuid);
    _activeSkipSegmentNotifier.value = null;
    await seek(seg.end);
  }
  @override
  void dismissActiveSegment() {
    final seg = _activeSkipSegmentNotifier.value;
    if (seg == null) return;
    dismissSegmentCalls++;
    _dismissedOrSkippedUuids.add(seg.uuid);
    _activeSkipSegmentNotifier.value = null;
  }
  @override
  int get audioCacheMaxMb => _audioCacheMaxMb;
  @override
  int get audioCacheBytes => _audioCacheBytes;
  @override
  bool get isCurrentTrackCached => _isCurrentTrackCached;
  @override
  bool get isCachingCurrentTrack => _isCachingCurrentTrack;
  @override
  double get cacheDownloadProgress => _cacheDownloadProgress;
  void seedCacheState({
    int? maxMb,
    int? bytes,
    bool? isCurrentCached,
    bool? isCaching,
  }) {
    if (maxMb != null) _audioCacheMaxMb = maxMb;
    if (bytes != null) _audioCacheBytes = bytes;
    if (isCurrentCached != null) _isCurrentTrackCached = isCurrentCached;
    if (isCaching != null) _isCachingCurrentTrack = isCaching;
    notifyListeners();
  }
  @override
  Future<void> refreshAudioCacheState() async {}
  @override
  Future<bool> isTrackCached(String videoId) async =>
      _isCurrentTrackCached && currentTrack?.videoId == videoId;
  @override
  Future<void> setAudioCacheMaxMb(int maxMb) async {
    _audioCacheMaxMb = maxMb < 0 ? 0 : maxMb;
    if (_audioCacheMaxMb == 0) {
      _audioCacheBytes = 0;
      _isCurrentTrackCached = false;
    }
    notifyListeners();
  }
  @override
  Future<bool> cacheCurrentTrack() async {
    cacheCurrentTrackCalls++;
    if (_audioCacheMaxMb <= 0 || currentTrack == null) return false;
    _isCurrentTrackCached = true;
    _audioCacheBytes += 4 * 1024 * 1024;
    notifyListeners();
    return true;
  }
  @override
  Future<void> clearAudioCache() async {
    clearAudioCacheCalls++;
    _audioCacheBytes = 0;
    _isCurrentTrackCached = false;
    notifyListeners();
  }
  @override
  Future<LyricsResult?> fetchCurrentLyrics({bool forceRefresh = false}) async {
    fetchLyricsCalls++;
    final err = stubLyricsError;
    if (err != null) throw err;
    return stubLyricsResult;
  }
  @override
  String? get statusMessage => _statusMessage;
  @override
  String? get currentAudioQualityLabel => _currentAudioQualityLabel;

  void seed({
    List<Track>? recommendations,
    List<Track>? discoverTrending,
    List<Track>? discoverNewReleases,
    List<DiscoverArtist>? discoverArtists,
    String? activeDiscoverGenre,
    List<Track>? searchResults,
    List<Track>? favorites,
    List<FollowedArtist>? followedArtists,
    List<Track>? followedLatestTracks,
    List<UserPlaylist>? playlists,
    Map<int, List<Track>>? playlistTracks,
    List<Track>? queue,
    int currentIndex = -1,
    Duration position = Duration.zero,
    Duration duration = Duration.zero,
    String? statusMessage,
    String? currentAudioQualityLabel,
    UpdateInfo? availableUpdate,
    GoogleSyncStatus? googleSyncStatus,
    bool? hasPendingBackupRestore,
    bool? autoBackupAvailable,
  }) {
    if (recommendations != null) {
      _recommendations = List<Track>.from(recommendations);
    }
    if (discoverTrending != null) {
      _discoverTrending = List<Track>.from(discoverTrending);
    }
    if (discoverNewReleases != null) {
      _discoverNewReleases = List<Track>.from(discoverNewReleases);
    }
    if (discoverArtists != null) {
      _discoverArtists = List<DiscoverArtist>.from(discoverArtists);
    }
    if (activeDiscoverGenre != null) {
      _activeDiscoverGenre = activeDiscoverGenre;
    }
    if (searchResults != null) {
      _searchResults
        ..clear()
        ..addAll(searchResults);
    }
    if (favorites != null) {
      _favorites
        ..clear()
        ..addAll(favorites);
    }
    if (followedArtists != null) {
      _followedArtists = List<FollowedArtist>.from(followedArtists);
    }
    if (followedLatestTracks != null) {
      _followedLatestTracks = List<Track>.from(followedLatestTracks);
    }
    if (playlists != null) {
      _playlists = List<UserPlaylist>.from(playlists);
    }
    if (playlistTracks != null) {
      _playlistTracks
        ..clear()
        ..addAll(
          playlistTracks.map((k, v) => MapEntry(k, List<Track>.from(v))),
        );
    }
    if (queue != null) _queue = List<Track>.from(queue);
    _currentIndex = currentIndex;
    _position = position;
    _positionNotifier.value = position;
    _duration = duration;
    _statusMessage = statusMessage;
    _currentAudioQualityLabel = currentAudioQualityLabel;
    _availableUpdate = availableUpdate;
    _googleSyncStatus = googleSyncStatus;
    if (hasPendingBackupRestore != null) {
      _hasPendingBackupRestore = hasPendingBackupRestore;
    }
    if (autoBackupAvailable != null) {
      _autoBackupAvailable = autoBackupAvailable;
    }
    notifyListeners();
  }

  @override
  bool isFavorite(String videoId) =>
      _favorites.any((t) => t.videoId == videoId);

  @override
  Future<void> toggleFavorite(Track track) async {
    if (isFavorite(track.videoId)) {
      _favorites.removeWhere((t) => t.videoId == track.videoId);
    } else {
      _favorites.add(track);
    }
    notifyListeners();
  }

  @override
  Future<int> createPlaylist(String name) async {
    final id = _nextPlaylistId++;
    _playlists.add(UserPlaylist(id: id, name: name, trackCount: 0));
    _playlistTracks[id] = [];
    notifyListeners();
    return id;
  }

  @override
  Future<void> deletePlaylist(int playlistId) async {
    deleteCalls++;
    _playlists.removeWhere((p) => p.id == playlistId);
    _playlistTracks.remove(playlistId);
    notifyListeners();
  }

  @override
  Future<List<Track>> getPlaylistTracks(int playlistId) async =>
      List.unmodifiable(_playlistTracks[playlistId] ?? const []);

  @override
  Future<void> addTrackToPlaylist(int playlistId, Track track) async {
    final list = _playlistTracks.putIfAbsent(playlistId, () => []);
    if (!list.any((t) => t.videoId == track.videoId)) {
      list.add(track);
    }
    notifyListeners();
  }

  @override
  Future<void> removeTrackFromPlaylist(int playlistId, String videoId) async {
    _playlistTracks[playlistId]?.removeWhere((t) => t.videoId == videoId);
    notifyListeners();
  }

  @override
  Future<void> seek(Duration position) async {
    lastSeek = position;
    _position = position;
    _positionNotifier.value = position;
    notifyListeners();
  }

  @override
  void addToQueue(Track track) {
    if (!_queue.any((t) => t.videoId == track.videoId)) {
      _queue.add(track);
      notifyListeners();
    }
  }

  @override
  Future<void> init() async {}
  @override
  Future<void> refreshLibrary() async {}
  @override
  Future<void> loadRecommendations() async {}
  @override
  Future<void> search(String query) async {}
  @override
  Future<void> playTrack(Track track, {List<Track>? fromList}) async {
    playTrackCalls++;
    lastPlayedTrack = track;
    lastPlayedFromList =
        fromList != null ? List<Track>.from(fromList) : null;
    if (fromList != null && fromList.isNotEmpty) {
      _queue = List<Track>.from(fromList);
      _currentIndex = _queue.indexWhere((t) => t.videoId == track.videoId);
      if (_currentIndex < 0) _currentIndex = 0;
    } else {
      _queue = [track];
      _currentIndex = 0;
    }
    _isPlaying = true;
    notifyListeners();
  }
  @override
  bool get canShuffleQueue {
    if (_queue.length < 2) return false;
    if (_currentIndex >= 0 && _currentIndex < _queue.length) {
      return _queue.length - _currentIndex - 1 >= 2;
    }
    return true;
  }

  @override
  int shuffleQueue() => debugShuffleQueueWithRandom(Random.secure());

  @override
  int debugShuffleQueueWithRandom(Random random) {
    shuffleQueueCalls++;
    if (!canShuffleQueue) return 0;
    if (_currentIndex >= 0 && _currentIndex < _queue.length) {
      final upcoming = _queue.sublist(_currentIndex + 1);
      for (var i = upcoming.length - 1; i > 0; i--) {
        final j = random.nextInt(i + 1);
        final tmp = upcoming[i];
        upcoming[i] = upcoming[j];
        upcoming[j] = tmp;
      }
      _queue = [..._queue.sublist(0, _currentIndex + 1), ...upcoming];
      notifyListeners();
      return upcoming.length;
    }
    final shuffled = List<Track>.from(_queue);
    for (var i = shuffled.length - 1; i > 0; i--) {
      final j = random.nextInt(i + 1);
      final tmp = shuffled[i];
      shuffled[i] = shuffled[j];
      shuffled[j] = tmp;
    }
    _queue = shuffled;
    notifyListeners();
    return shuffled.length;
  }

  @override
  Future<int> playShuffled(
    List<Track> tracks, {
    String? label,
  }) async {
    playShuffledCalls++;
    lastShuffleLabel = label;
    final playable = PlayerController.shuffleTrackList(
      tracks,
      isBlocked: isTrackBlocked,
    );
    if (playable.isEmpty) return 0;
    _queue = List<Track>.from(playable);
    _currentIndex = 0;
    lastPlayedTrack = _queue.first;
    lastPlayedFromList = List<Track>.from(_queue);
    _isPlaying = true;
    notifyListeners();
    return _queue.length;
  }

  @override
  Future<int> playArtistShuffled(
    List<Track> tracks, {
    String? artistName,
  }) async {
    playArtistShuffledCalls++;
    lastShuffleArtistName = artistName;
    return playShuffled(tracks, label: artistName);
  }

  @override
  void dispose() {
    _positionNotifier.dispose();
    _sleepTimerRemainingNotifier.dispose();
    _activeSkipSegmentNotifier.dispose();
    super.dispose();
  }

  @override
  Future<void> togglePlayPause() async {
    _isPlaying = !_isPlaying;
    notifyListeners();
  }

  @override
  Future<void> debugHandleTrackCompleted() async {}
  @override
  Future<void> next({bool fromNaturalCompletion = false}) async {}
  @override
  Future<void> previous() async {}
  @override
  void toggleAutoRadio() {
    _autoRadio = !_autoRadio;
    notifyListeners();
  }

  @override
  void toggleLowDataMode() {
    _lowDataMode = !_lowDataMode;
    notifyListeners();
  }
}

void main() {
  group('LocalStore playlist and library CRUD', () {
    late LocalStore store;

    setUp(() {
      store = LocalStore(dbPath: inMemoryDatabasePath);
    });

    tearDown(() async {
      await store.close();
    });

    test('creates playlist, adds/removes tracks, and deletes atomically',
        () async {
      const t1 = Track(
        videoId: 'v1',
        title: 'Track One',
        artist: 'Artist A',
        durationSeconds: 180,
      );
      const t2 = Track(
        videoId: 'v2',
        title: 'Track Two',
        artist: 'Artist B',
        durationSeconds: 200,
      );

      final id = await store.createPlaylist('Night Drive');
      await store.addTrackToPlaylist(id, t1);
      await store.addTrackToPlaylist(id, t2);

      var playlists = await store.getPlaylists();
      expect(playlists.length, 1);
      expect(playlists.first.name, 'Night Drive');
      expect(playlists.first.trackCount, 2);

      var tracks = await store.getPlaylistTracks(id);
      expect(tracks.map((t) => t.videoId), ['v1', 'v2']);

      await store.removeTrackFromPlaylist(id, 'v1');
      tracks = await store.getPlaylistTracks(id);
      expect(tracks.map((t) => t.videoId), ['v2']);

      await store.deletePlaylist(id);
      playlists = await store.getPlaylists();
      expect(playlists, isEmpty);
    });

    test('rejects empty playlist names', () async {
      expect(() => store.createPlaylist('   '), throwsArgumentError);
    });

    test('toggles favorites and records history', () async {
      const t1 = Track(videoId: 'f1', title: 'Fav', artist: 'Art');
      expect(await store.toggleFavorite(t1), isTrue);
      expect(await store.isFavorite('f1'), isTrue);
      expect(await store.toggleFavorite(t1), isFalse);
      expect(await store.isFavorite('f1'), isFalse);

      await store.recordHistory(t1);
      final hist = await store.getRecentHistory();
      expect(hist.length, 1);
      expect(hist.first.videoId, 'f1');
    });

    test('blocks and unblocks artists, auto-unfollows, and matches collabs',
        () async {
      await store.followArtist('UCbad', 'Bad Artist');
      expect(await store.isArtistFollowed('UCbad'), isTrue);

      final blocked =
          await store.blockArtist(artistId: 'UCbad', name: 'Bad Artist');
      expect(await store.isArtistFollowed('UCbad'), isFalse);
      expect(blocked.matches(trackArtistId: 'UCbad', trackArtistName: 'Alias'),
          isTrue);
      expect(
          blocked.matches(
              trackArtistId: null, trackArtistName: 'Good One feat. Bad Artist'),
          isTrue);
      expect(
          blocked.matches(
              trackArtistId: null, trackArtistName: 'Totally Different'),
          isFalse);

      final snap = await store.exportSyncSnapshot();
      expect((snap['blockedArtists'] as List).length, 1);

      await store.unblockArtist(artistKey: blocked.artistKey);
      expect(await store.getBlockedArtists(), isEmpty);
    });

    test('mergeSyncSnapshot validates types, videoId format, and importSyncJson enforces size cap', () async {
      await store.mergeSyncSnapshot({
        'favorites': [
          'not-a-map',
          {'videoId': 'bad?id=1', 'title': 'Bad', 'artist': 'X'},
          {
            'videoId': 'dQw4w9WgXcQ',
            'title': 'Valid Track',
            'artist': 'Valid Artist',
            'durationSeconds': 'not-an-int',
            'sourceType': 'SONG',
          },
        ],
        'followedArtists': 'not-a-list',
        'playlists': [
          {
            'name': 'Safe Mix',
            'tracks': [
              {'videoId': '../evil', 'title': 'Nope', 'artist': 'Nope'},
              {'videoId': 'abc123XYZ', 'title': 'OK', 'artist': 'Artist'},
            ],
          },
        ],
      });

      final favs = await store.getFavorites();
      expect(favs.length, 1);
      expect(favs.first.videoId, 'dQw4w9WgXcQ');
      expect(favs.first.durationSeconds, isNull);

      final pls = await store.getPlaylists();
      expect(pls.length, 1);
      expect(pls.first.trackCount, 1);

      expect(
        () => store.importSyncJson('x' * (LocalStore.maxSyncJsonBytes + 1)),
        throwsArgumentError,
      );
    });

    test('deletePref removes stored preference key', () async {
      await store.setPref('legacy_key', 'secret');
      expect(await store.getPref('legacy_key'), 'secret');
      await store.deletePref('legacy_key');
      expect(await store.getPref('legacy_key'), isNull);
    });
  });

  group('PlayerController security helpers', () {
    test('syncWithPc rejects public http host, userInfo, and invalid PIN', () async {
      final ctrl = PlayerController(
        localStore: LocalStore(dbPath: inMemoryDatabasePath),
      );
      addTearDown(ctrl.dispose);

      await expectLater(
        () => ctrl.syncWithPc('http://evil.example:8765', '1234'),
        throwsArgumentError,
      );
      await expectLater(
        () => ctrl.syncWithPc('http://user:pass@192.168.1.10:8765', '1234'),
        throwsArgumentError,
      );
      await expectLater(
        () => ctrl.syncWithPc('http://192.168.1.10:8765', 'ab12'),
        throwsArgumentError,
      );
    });

    test('sanitizeErrorMessage redacts signed URLs, tokens, and local paths', () {
      final msg = PlayerController.sanitizeErrorMessage(
        StateError(
          'Failed https://rr1.googlevideo.com/videoplayback?sig=secret '
          'Bearer eyJhbGciOiJIUzI1NiJ9 ghp_supersecret123 /data/user/0/app/cache/x.apk',
        ),
      );
      expect(msg, isNot(contains('googlevideo.com')));
      expect(msg, isNot(contains('eyJhbGci')));
      expect(msg, isNot(contains('ghp_supersecret123')));
      expect(msg, isNot(contains('/data/user/0')));
    });

    test('migrates legacy app_prefs github_token into secure vault and deletes SQLite row', () async {
      final store = LocalStore(dbPath: inMemoryDatabasePath);
      final vault = InMemorySecureVault();
      await store.setPref('github_token', 'ghp_legacytoken123');
      final ctrl = PlayerController(localStore: store, secureVault: vault);
      addTearDown(ctrl.dispose);

      expect(await ctrl.hasSavedGithubToken(), isTrue);
      expect(await vault.read(GoogleSyncService.githubTokenKey), 'ghp_legacytoken123');
      expect(await store.getPref('github_token'), isNull);
    });

    test('auto-backup fires safely without throwing when native channel unavailable', () async {
      final store = LocalStore(dbPath: inMemoryDatabasePath);
      final ctrl = PlayerController(localStore: store);
      addTearDown(ctrl.dispose);

      const track = Track(
        videoId: 'dQw4w9WgXcQ',
        title: 'Backup Safe Track',
        artist: 'Artist',
        durationSeconds: 180,
      );
      await ctrl.toggleFavorite(track);
      await ctrl.followArtist(
        const FollowedArtist(artistId: 'UCtest1', name: 'Test Artist'),
      );
      await ctrl.blockArtist(artistId: 'UCblk1', artistName: 'Blocked Artist');
      final pid = await ctrl.createPlaylist('Auto Backup Mix');
      await ctrl.addTrackToPlaylist(pid, track);
      await ctrl.removeTrackFromPlaylist(pid, track.videoId);
      await ctrl.deletePlaylist(pid);

      expect(await ctrl.backupLibraryNow(), isFalse);
      expect(await ctrl.restoreLibraryFromDevice(), equals(0));
      expect(ctrl.hasPendingBackupRestore, isFalse);

      // Verify snapshot itself contains only non-sensitive library data.
      final snap = jsonDecode(await ctrl.exportSyncJson()) as Map<String, dynamic>;
      expect(
        snap.keys.toSet(),
        equals({'favorites', 'followedArtists', 'blockedArtists', 'playlists'}),
      );
    });
  });

  group('TerminalPlayerScreen UI & UX', () {
    testWidgets('renders on narrow 320px screen without overflow',
        (tester) async {
      tester.view.physicalSize = const Size(320, 568);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final ctrl = FakePlayerController()
        ..seed(
          recommendations: const [
            Track(
              videoId: 't1',
              title: 'Very Long Track Title That Should Ellipsize Cleanly',
              artist: 'Very Long Artist Name',
              durationSeconds: 210,
            ),
          ],
          queue: const [
            Track(
              videoId: 't1',
              title: 'Now Playing Track',
              artist: 'Artist',
              durationSeconds: 210,
            ),
          ],
          currentIndex: 0,
          position: Duration.zero,
          duration: const Duration(seconds: 210),
        );

      await tester.pumpWidget(
        MaterialApp(
          theme: TerminalTheme.build(),
          home: TerminalPlayerScreen(controller: ctrl),
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.text('YTM'), findsOneWidget);
      expect(find.text('Now Playing Track'), findsOneWidget);
      expect(find.textContaining('00:00 / 03:30'), findsOneWidget);
    });

    testWidgets('track action sheet scrolls cleanly with many playlists',
        (tester) async {
      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final playlists = List.generate(
        15,
        (i) =>
            UserPlaylist(id: i + 1, name: 'Playlist ${i + 1}', trackCount: i),
      );
      final ctrl = FakePlayerController()
        ..seed(
          recommendations: const [
            Track(
              videoId: 't1',
              title: 'Sample Song',
              artist: 'Artist',
              durationSeconds: 180,
            ),
          ],
          playlists: playlists,
        );

      await tester.pumpWidget(
        MaterialApp(
          theme: TerminalTheme.build(),
          home: TerminalPlayerScreen(controller: ctrl),
        ),
      );
      await tester.pumpAndSettle();

      await tester.longPress(find.text('Sample Song'));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.text('Playlist 1'), findsOneWidget);
    });

    testWidgets('playlist delete asks for confirmation before deleting',
        (tester) async {
      final ctrl = FakePlayerController()
        ..seed(
          playlists: const [
            UserPlaylist(id: 1, name: 'Roadtrip', trackCount: 3),
          ],
        );

      await tester.pumpWidget(
        MaterialApp(
          theme: TerminalTheme.build(),
          home: TerminalPlayerScreen(controller: ctrl),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Listeler'));
      await tester.pumpAndSettle();

      await tester.tap(find.byIcon(Icons.delete_outline_rounded));
      await tester.pumpAndSettle();

      expect(find.text('Listeyi Sil'), findsOneWidget);
      expect(ctrl.deleteCalls, 0);

      await tester.tap(find.text('Sil'));
      await tester.pumpAndSettle();

      expect(ctrl.deleteCalls, 1);
      expect(find.text('Roadtrip'), findsNothing);
    });

    testWidgets('mini-player opens Now Playing sheet and slider seeks cleanly',
        (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final ctrl = FakePlayerController()
        ..seed(
          queue: const [
            Track(
              videoId: 't1',
              title: 'Seekable Song',
              artist: 'Artist',
              durationSeconds: 100,
            ),
          ],
          currentIndex: 0,
          position: const Duration(seconds: 10),
          duration: const Duration(seconds: 100),
          currentAudioQualityLabel: 'OPUS 160k',
        );

      await tester.pumpWidget(
        MaterialApp(
          theme: TerminalTheme.build(),
          home: TerminalPlayerScreen(controller: ctrl),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Seekable Song'));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.byKey(const Key('audio_quality_pill')), findsOneWidget);
      expect(find.text('OPUS 160k'), findsOneWidget);
      expect(find.text('00:10'), findsOneWidget);
      expect(find.text('01:40'), findsOneWidget);

      final sliderFinder = find.byKey(const Key('now_playing_slider'));
      expect(sliderFinder, findsOneWidget);

      await tester.drag(sliderFinder, const Offset(100, 0));
      await tester.pumpAndSettle();

      expect(ctrl.lastSeek, isNotNull);
      expect(ctrl.lastSeek!.inSeconds, greaterThan(10));
    });

    testWidgets('mini-player shows 1-tap retry button on playback error',
        (tester) async {
      final ctrl = FakePlayerController()
        ..seed(
          queue: const [
            Track(
              videoId: 't1',
              title: 'Flaky Song',
              artist: 'Artist',
              durationSeconds: 180,
            ),
          ],
          currentIndex: 0,
          statusMessage: 'playback error: Source error',
        );

      await tester.pumpWidget(
        MaterialApp(
          theme: TerminalTheme.build(),
          home: TerminalPlayerScreen(controller: ctrl),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Tekrar Dene'), findsOneWidget);
      await tester.tap(find.text('Tekrar Dene'));
      await tester.pumpAndSettle();

      expect(ctrl.retryCalls, 1);
    });

    testWidgets('Update dialog shows GitHub Releases, Direct APK, and 1-tap CTA',
        (tester) async {
      final ctrl = FakePlayerController()
        ..seed(
          availableUpdate: const UpdateInfo(
            hasUpdate: true,
            latestVersion: '1.2.0',
            downloadUrl: 'https://example.com/app-arm64-v8a-release.apk',
            releaseNotes: '- Daha hızlı ses akışı',
            expectedSha256:
                'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
            fileSizeBytes: 22 * 1024 * 1024,
          ),
        );
      ctrl.savedPrefs['github_update_repo'] = 'owner/ytm-terminal';

      await tester.pumpWidget(
        MaterialApp(
          theme: TerminalTheme.build(),
          home: TerminalPlayerScreen(controller: ctrl),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('header_update_btn')));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.text('Tek Dokunuşla Güncelle (v1.2.0)'), findsOneWidget);
      expect(find.text('SHA-256 bütünlük doğrulaması aktif'), findsOneWidget);
      expect(find.text('GITHUB REPO (owner/repo)'), findsOneWidget);
      expect(find.text('owner/ytm-terminal'), findsOneWidget);
      expect(find.text('Güncellemeleri Kontrol Et'), findsOneWidget);

      await tester.tap(find.text('Doğrudan APK'));
      await tester.pumpAndSettle();
      expect(
        find.text('DOĞRUDAN APK BAĞLANTISI (HTTPS / LAN)'),
        findsOneWidget,
      );
      expect(find.text('APK İndir ve Yükle'), findsOneWidget);

      await tester.tap(find.text('Kapat'));
      await tester.pumpAndSettle();
      expect(find.text('Uygulama Güncelleme'), findsNothing);
    });

    testWidgets(
        'Sync sheet shows Google drive.appdata security badge and connected controls',
        (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final ctrl = FakePlayerController()
        ..seed(
          googleSyncStatus: GoogleSyncStatus(
            isConnected: true,
            accountEmail: 'music@gmail.com',
            hasPassphrase: true,
            lastSyncedAt: DateTime(2026, 12, 17, 10, 0),
          ),
        );

      await tester.pumpWidget(
        MaterialApp(
          theme: TerminalTheme.build(),
          home: TerminalPlayerScreen(controller: ctrl),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('header_sync_btn')));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.text('Google Hesabı ile Güvenli Eşitle'), findsOneWidget);
      expect(
        find.textContaining('Yalnızca gizli drive.appdata uygulama alanı'),
        findsOneWidget,
      );
      expect(
        find.textContaining('Android Keystore donanım şifrelemesi'),
        findsOneWidget,
      );
      expect(find.text('music@gmail.com'), findsOneWidget);
      expect(find.text('E2E ŞİFRELİ'), findsOneWidget);
      expect(find.text('Şimdi Eşitle'), findsOneWidget);
      expect(find.text('Bağlantıyı Kes & Yetkiyi İptal Et'), findsOneWidget);

      await tester.tap(find.text('Şimdi Eşitle'));
      await tester.pumpAndSettle();
      expect(ctrl.googleSyncCalls, 1);

      await tester.tap(find.text('Bağlantıyı Kes & Yetkiyi İptal Et'));
      await tester.pumpAndSettle();
      expect(ctrl.googleDisconnectCalls, 1);
      expect(find.text('Google ile Güvenli Bağlan'), findsOneWidget);
    });

    testWidgets(
        'Discover page shows genres, trending artists carousel, new releases, and trends without overflow',
        (tester) async {
      tester.view.physicalSize = const Size(360, 740);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final ctrl = FakePlayerController()
        ..seed(
          discoverArtists: const [
            DiscoverArtist(
              artistId: 'UCabc123',
              name: 'Blok3',
              subtitle: '2,35 Mn abone',
            ),
            DiscoverArtist(
              artistId: 'UCdef456',
              name: 'mor ve ötesi',
              subtitle: '1,1 Mn abone',
            ),
          ],
          discoverNewReleases: const [
            Track(
              videoId: 'new1',
              title: 'Yeni Şarkı',
              artist: 'Blok3',
              durationSeconds: 185,
              sourceType: 'NEW',
            ),
          ],
          discoverTrending: const [
            Track(
              videoId: 'tr1',
              title: 'Trend Şarkı',
              artist: 'mor ve ötesi',
              durationSeconds: 220,
              sourceType: 'TREND',
            ),
          ],
        );

      await tester.pumpWidget(
        MaterialApp(
          theme: TerminalTheme.build(),
          home: TerminalPlayerScreen(controller: ctrl),
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.text('Türkçe Pop'), findsOneWidget);
      expect(find.text('POPÜLER & YENİ SANATÇILAR'), findsOneWidget);
      expect(find.text('Blok3'), findsNWidgets(2));
      expect(find.text('YENİ ÇIKANLAR'), findsOneWidget);
      expect(find.text('Yeni Şarkı'), findsOneWidget);
      expect(find.text('TRENDLER & HİT ŞARKILAR'), findsOneWidget);
      expect(find.text('Trend Şarkı'), findsOneWidget);

      await tester.tap(find.text('Türkçe Pop'));
      await tester.pumpAndSettle();
      expect(ctrl.activeDiscoverGenre, 'Türkçe Pop');
    });

    testWidgets(
        'Artists Engelli tab displays blocked artists and allows unblocking',
        (tester) async {
      final ctrl = FakePlayerController();
      await ctrl.blockArtist(artistId: 'UCblk1', artistName: 'İstenmeyen Sanatçı');

      await tester.pumpWidget(
        MaterialApp(
          theme: TerminalTheme.build(),
          home: TerminalPlayerScreen(controller: ctrl),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Sanatçılar'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Engelli (1)'));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.text('İstenmeyen Sanatçı'), findsOneWidget);
      expect(find.text('Engeli Kaldır'), findsOneWidget);

      await tester.tap(find.text('Engeli Kaldır'));
      await tester.pumpAndSettle();

      expect(ctrl.blockedArtists, isEmpty);
      expect(find.text('Engellenen sanatçı yok'), findsOneWidget);
    });

    testWidgets(
        'track & artist cards stay clean idle and open actions on long-press',
        (tester) async {
      final ctrl = FakePlayerController()
        ..seed(
          discoverArtists: const [
            DiscoverArtist(
              artistId: 'UCart1',
              name: 'Test Sanatçı',
              subtitle: '100 B abone',
            ),
          ],
          discoverTrending: const [
            Track(
              videoId: 's1',
              title: 'Temiz Şarkı',
              artist: 'Test Sanatçı',
              durationSeconds: 180,
            ),
          ],
        );

      await tester.pumpWidget(
        MaterialApp(
          theme: TerminalTheme.build(),
          home: TerminalPlayerScreen(controller: ctrl),
        ),
      );
      await tester.pumpAndSettle();

      // Idle rows stay uncluttered: no permanent star/add/follow clutter buttons.
      expect(find.byIcon(Icons.star_outline_rounded), findsNothing);
      expect(find.text('+ Takip Et'), findsNothing);

      // Long-press on artist card opens artist action sheet.
      await tester.longPress(find.text('Test Sanatçı').first);
      await tester.pumpAndSettle();
      expect(find.text('Profili Aç'), findsOneWidget);
      expect(find.text('Takip Et'), findsOneWidget);
      expect(find.text('Sanatçıyı Engelle'), findsOneWidget);

      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle();

      // Long-press on song card opens track action sheet.
      await tester.longPress(find.text('Temiz Şarkı'));
      await tester.pumpAndSettle();
      expect(find.text('Sıraya Ekle'), findsOneWidget);
      expect(find.text('Favorilere Ekle'), findsOneWidget);
      expect(find.textContaining('Sanatçıyı Engelle'), findsOneWidget);
    });

    testWidgets(
        'Artist Profile Karıştır button deduplicates, filters blocked tracks, shuffles, and plays',
        (tester) async {
      tester.view.physicalSize = const Size(360, 740);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      const t1 = Track(videoId: 'a1', title: 'Şarkı 1', artist: 'Test Sanatçı');
      const t2 = Track(videoId: 'a2', title: 'Şarkı 2', artist: 'Test Sanatçı');
      const t3 = Track(videoId: 'a3', title: 'Şarkı 3', artist: 'Test Sanatçı');
      const t4 = Track(videoId: 'a4', title: 'Şarkı 4', artist: 'Test Sanatçı');
      const blockedTrack = Track(
        videoId: 'blk1',
        title: 'Engelli Düet',
        artist: 'Test Sanatçı feat. Yasaklı',
      );

      final ctrl = FakePlayerController()
        ..seed(
          discoverArtists: const [
            DiscoverArtist(
              artistId: 'UCart1',
              name: 'Test Sanatçı',
              subtitle: '100 B abone',
            ),
          ],
        );
      await ctrl.blockArtist(artistName: 'Yasaklı');
      ctrl.stubArtistProfile = const ArtistProfile(
        artistId: 'UCart1',
        name: 'Test Sanatçı',
        allTracks: [t1, t2, blockedTrack],
        popularTracks: [t2, t3], // t2 duplicate should be deduplicated
        latestTracks: [t3, t4], // t3 duplicate should be deduplicated
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: TerminalTheme.build(),
          home: TerminalPlayerScreen(controller: ctrl),
        ),
      );
      await tester.pumpAndSettle();

      // Open Artist Profile from Discover carousel.
      await tester.tap(find.text('Test Sanatçı').first);
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.byKey(const Key('artist_play_btn')), findsOneWidget);
      final shuffleBtn = find.byKey(const Key('artist_shuffle_btn'));
      expect(shuffleBtn, findsOneWidget);
      expect(find.text('Karıştır'), findsOneWidget);
      expect(find.text('4 şarkı'), findsOneWidget);

      await tester.tap(shuffleBtn);
      await tester.pumpAndSettle();

      expect(ctrl.playArtistShuffledCalls, 1);
      expect(ctrl.lastShuffleArtistName, 'Test Sanatçı');
      expect(ctrl.lastPlayedFromList, isNotNull);
      expect(
        ctrl.lastPlayedFromList!.map((t) => t.videoId).toSet(),
        equals({'a1', 'a2', 'a3', 'a4'}),
      );
      expect(ctrl.lastPlayedFromList!.length, 4);
      expect(
        find.text('Test Sanatçı — 4 şarkı karıştırılarak çalınıyor'),
        findsOneWidget,
      );
    });

    testWidgets(
        'Artist Profile Karıştır button is disabled when artist has no tracks',
        (tester) async {
      final ctrl = FakePlayerController()
        ..seed(
          discoverArtists: const [
            DiscoverArtist(
              artistId: 'UCempty',
              name: 'Boş Sanatçı',
              subtitle: '0 abone',
            ),
          ],
        );

      await tester.pumpWidget(
        MaterialApp(
          theme: TerminalTheme.build(),
          home: TerminalPlayerScreen(controller: ctrl),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Boş Sanatçı').first);
      await tester.pumpAndSettle();

      final btn = tester.widget<OutlinedButton>(
        find.byKey(const Key('artist_shuffle_btn')),
      );
      expect(btn.onPressed, isNull);
      expect(ctrl.playTrackCalls, 0);
    });

    testWidgets(
        'pending device backup banner is visible and 1-tap restore triggers restoreLibraryFromDevice',
        (tester) async {
      tester.view.physicalSize = const Size(360, 740);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final ctrl = FakePlayerController()
        ..stubRestoreCount = 4
        ..seed(hasPendingBackupRestore: true);

      await tester.pumpWidget(
        MaterialApp(
          theme: TerminalTheme.build(),
          home: TerminalPlayerScreen(controller: ctrl),
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.byKey(const Key('backup_restore_banner')), findsOneWidget);
      expect(
        find.text(
          'Önceki yedeğiniz bulundu — takip ettiğiniz sanatçılar ve listeler',
        ),
        findsOneWidget,
      );

      await tester.tap(find.byKey(const Key('backup_restore_cta')));
      await tester.pumpAndSettle();

      expect(ctrl.restoreLibraryCalls, 1);
      expect(ctrl.hasPendingBackupRestore, isFalse);
      expect(find.byKey(const Key('backup_restore_banner')), findsNothing);
      expect(
        find.text('4 öğe cihaz yedeğinden geri yüklendi'),
        findsOneWidget,
      );
    });

    testWidgets(
        'Sync sheet shows device backup buttons and non-sensitive path note',
        (tester) async {
      final ctrl = FakePlayerController();

      await tester.pumpWidget(
        MaterialApp(
          theme: TerminalTheme.build(),
          home: TerminalPlayerScreen(controller: ctrl),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('header_sync_btn')));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.text('Cihaza Yedekle'), findsOneWidget);
      expect(find.text('Cihaz Yedeğinden Geri Yükle'), findsOneWidget);
      expect(
        find.textContaining('Downloads/YTM_Terminal/ytm_library_backup.json'),
        findsOneWidget,
      );

      await tester.ensureVisible(find.byKey(const Key('device_backup_save_btn')));
      await tester.tap(find.byKey(const Key('device_backup_save_btn')));
      await tester.pumpAndSettle();
      expect(ctrl.backupLibraryCalls, 1);

      await tester.ensureVisible(
        find.byKey(const Key('device_backup_restore_btn')),
      );
      await tester.tap(find.byKey(const Key('device_backup_restore_btn')));
      await tester.pumpAndSettle();
      expect(ctrl.restoreLibraryCalls, 1);
    });

    testWidgets(
        'signature-mismatch warning dialog triggers backupLibraryNow before installApk',
        (tester) async {
      final apkSha = 'a' * 64;
      final callOrder = <String>[];
      final ctrl = FakePlayerController()
        ..updateService = _StubSignatureUpdateService(
          cachedPath: '/cache/updates/ytm_1.4.0.apk',
          signatureResult: const ApkSignatureCheck(
            matches: false,
            packageMatches: true,
            installedCert: '1111222233334444',
            apkCert: 'aaaabbbbccccdddd',
          ),
          onInstall: () async {
            callOrder.add('install');
          },
        )
        ..onBackupLibrary = () async {
          callOrder.add('backup');
        }
        ..savedPrefs[UpdateService.prefAutoUpdateCheck] = 'false'
        ..savedPrefs[UpdateService.prefAutoUpdateDownload] = 'false'
        ..savedPrefs[UpdateService.prefDownloadedApkPath] =
            '/cache/updates/ytm_1.4.0.apk'
        ..savedPrefs[UpdateService.prefDownloadedApkVersion] = '1.4.0'
        ..savedPrefs[UpdateService.prefDownloadedApkSha256] = apkSha
        ..seed(
          availableUpdate: UpdateInfo(
            hasUpdate: true,
            latestVersion: '1.4.0',
            downloadUrl: 'https://example.com/app-arm64-v8a-release.apk',
            expectedSha256: apkSha,
          ),
        );

      await tester.pumpWidget(
        MaterialApp(
          theme: TerminalTheme.build(),
          home: TerminalPlayerScreen(controller: ctrl),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('auto_update_banner_cta')));
      await tester.pumpAndSettle();

      expect(
        find.textContaining('Farklı imza anahtarı tespit edildi!'),
        findsOneWidget,
      );
      expect(find.text('Şimdi Yedekle & Devam Et'), findsOneWidget);
      expect(find.text('İptal'), findsOneWidget);
      expect(ctrl.backupLibraryCalls, 0);
      expect(callOrder, isEmpty);

      await tester.tap(find.byKey(const Key('sig_mismatch_backup_continue_btn')));
      await tester.pumpAndSettle();

      expect(ctrl.backupLibraryCalls, 1);
      expect(callOrder, equals(['backup', 'install']));
    });

    testWidgets(
        'Discover new releases and trends Karıştır buttons work cleanly at 360px',
        (tester) async {
      tester.view.physicalSize = const Size(360, 740);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final ctrl = FakePlayerController()
        ..seed(
          discoverNewReleases: const [
            Track(videoId: 'n1', title: 'Yeni 1', artist: 'Sanatçı A'),
            Track(videoId: 'n2', title: 'Yeni 2', artist: 'Sanatçı B'),
            Track(videoId: 'n1', title: 'Yeni 1 Dup', artist: 'Sanatçı A'),
            Track(videoId: 'blk', title: 'Yasaklı Parça', artist: 'Yasaklı'),
          ],
          discoverTrending: const [
            Track(videoId: 'tr1', title: 'Trend 1', artist: 'Sanatçı C'),
            Track(videoId: 'tr2', title: 'Trend 2', artist: 'Sanatçı D'),
          ],
        );
      await ctrl.blockArtist(artistName: 'Yasaklı');

      await tester.pumpWidget(
        MaterialApp(
          theme: TerminalTheme.build(),
          home: TerminalPlayerScreen(controller: ctrl),
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.byKey(const Key('discover_new_shuffle_btn')), findsOneWidget);
      expect(
        find.byKey(const Key('discover_trend_shuffle_btn')),
        findsOneWidget,
      );

      await tester.tap(find.byKey(const Key('discover_new_shuffle_btn')));
      await tester.pumpAndSettle();
      expect(ctrl.playShuffledCalls, 1);
      expect(
        ctrl.lastPlayedFromList!.map((t) => t.videoId).toSet(),
        equals({'n1', 'n2'}),
      );
      expect(
        find.text('Yeni çıkanlar — 2 şarkı karıştırılarak çalınıyor'),
        findsOneWidget,
      );

      await tester.tap(find.byKey(const Key('discover_trend_shuffle_btn')));
      await tester.pumpAndSettle();
      expect(ctrl.playShuffledCalls, 2);
      expect(
        ctrl.lastPlayedFromList!.map((t) => t.videoId).toSet(),
        equals({'tr1', 'tr2'}),
      );
      expect(
        find.text('Trendler — 2 şarkı karıştırılarak çalınıyor'),
        findsOneWidget,
      );
    });

    testWidgets(
        'Search results Karıştır button filters blocked tracks and shows count',
        (tester) async {
      tester.view.physicalSize = const Size(360, 740);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final ctrl = FakePlayerController()
        ..seed(
          searchResults: const [
            Track(videoId: 's1', title: 'Arama 1', artist: 'Sanatçı 1'),
            Track(videoId: 's2', title: 'Arama 2', artist: 'Sanatçı 2'),
            Track(videoId: 'sb', title: 'Engelli', artist: 'Yasaklı'),
          ],
        );
      await ctrl.blockArtist(artistName: 'Yasaklı');

      await tester.pumpWidget(
        MaterialApp(
          theme: TerminalTheme.build(),
          home: TerminalPlayerScreen(controller: ctrl),
        ),
      );
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField), 'test');
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.text('ARAMA SONUÇLARI (2)'), findsOneWidget);
      final searchBtn = find.byKey(const Key('search_shuffle_btn'));
      expect(searchBtn, findsOneWidget);

      await tester.tap(searchBtn);
      await tester.pumpAndSettle();

      expect(ctrl.playShuffledCalls, 1);
      expect(
        ctrl.lastPlayedFromList!.map((t) => t.videoId).toSet(),
        equals({'s1', 's2'}),
      );
      expect(
        find.text('Arama sonuçları — 2 şarkı karıştırılarak çalınıyor'),
        findsOneWidget,
      );
    });

    testWidgets(
        'Followed Artists Latest Karıştır button shuffles latest tracks cleanly',
        (tester) async {
      tester.view.physicalSize = const Size(360, 740);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final ctrl = FakePlayerController()
        ..seed(
          followedArtists: const [
            FollowedArtist(artistId: 'UCf1', name: 'Takip Sanatçı'),
          ],
          followedLatestTracks: const [
            Track(videoId: 'fl1', title: 'Son 1', artist: 'Takip Sanatçı'),
            Track(videoId: 'fl2', title: 'Son 2', artist: 'Takip Sanatçı'),
          ],
        );

      await tester.pumpWidget(
        MaterialApp(
          theme: TerminalTheme.build(),
          home: TerminalPlayerScreen(controller: ctrl),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Sanatçılar'));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.text('SON ŞARKILAR (2)'), findsOneWidget);
      await tester.tap(find.byKey(const Key('followed_latest_shuffle_btn')));
      await tester.pumpAndSettle();

      expect(ctrl.playShuffledCalls, 1);
      expect(
        ctrl.lastPlayedFromList!.map((t) => t.videoId).toSet(),
        equals({'fl1', 'fl2'}),
      );
    });

    testWidgets(
        'Favorites and Playlist Detail show Tümünü Çal + Karıştır without 360px overflow',
        (tester) async {
      tester.view.physicalSize = const Size(360, 740);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      const fav1 = Track(videoId: 'f1', title: 'Fav 1', artist: 'A');
      const fav2 = Track(videoId: 'f2', title: 'Fav 2', artist: 'B');
      const favBlk = Track(videoId: 'fb', title: 'Fav Blk', artist: 'Yasaklı');
      const pl1 = Track(videoId: 'p1', title: 'Pl 1', artist: 'C');
      const pl2 = Track(videoId: 'p2', title: 'Pl 2', artist: 'D');

      final ctrl = FakePlayerController()
        ..seed(
          favorites: const [fav1, fav2, favBlk],
          playlists: const [
            UserPlaylist(
              id: 7,
              name: 'Çok Uzun Gece Sürüşü Çalma Listesi Başlığı',
              trackCount: 2,
            ),
          ],
          playlistTracks: {
            7: const [pl1, pl2],
          },
        );
      await ctrl.blockArtist(artistName: 'Yasaklı');

      await tester.pumpWidget(
        MaterialApp(
          theme: TerminalTheme.build(),
          home: TerminalPlayerScreen(controller: ctrl),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Listeler'));
      await tester.pumpAndSettle();

      // Favorites detail
      await tester.tap(find.text('Favorilerim'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byKey(const Key('favorites_play_all_btn')), findsOneWidget);
      expect(find.byKey(const Key('favorites_shuffle_btn')), findsOneWidget);

      await tester.tap(find.byKey(const Key('favorites_shuffle_btn')));
      await tester.pumpAndSettle();
      expect(ctrl.playShuffledCalls, 1);
      expect(
        ctrl.lastPlayedFromList!.map((t) => t.videoId).toSet(),
        equals({'f1', 'f2'}),
      );

      // Back to Playlists & open Playlist Detail
      await tester.tap(find.byIcon(Icons.arrow_back_rounded));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Çok Uzun Gece Sürüşü Çalma Listesi Başlığı'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byKey(const Key('playlist_play_all_btn')), findsOneWidget);
      expect(find.byKey(const Key('playlist_shuffle_btn')), findsOneWidget);

      await tester.tap(find.byKey(const Key('playlist_shuffle_btn')));
      await tester.pumpAndSettle();
      expect(ctrl.playShuffledCalls, 2);
      expect(
        ctrl.lastPlayedFromList!.map((t) => t.videoId).toSet(),
        equals({'p1', 'p2'}),
      );
    });

    testWidgets(
        'Queue and Now Playing Karıştır buttons shuffle upcoming without interrupting active track',
        (tester) async {
      tester.view.physicalSize = const Size(360, 740);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      const t0 = Track(videoId: 'q0', title: 'Aktif Şarkı', artist: 'A');
      const t1 = Track(videoId: 'q1', title: 'Sıradaki 1', artist: 'B');
      const t2 = Track(videoId: 'q2', title: 'Sıradaki 2', artist: 'C');
      const t3 = Track(videoId: 'q3', title: 'Sıradaki 3', artist: 'D');

      final ctrl = FakePlayerController()
        ..seed(
          queue: const [t0, t1, t2, t3],
          currentIndex: 0,
          duration: const Duration(seconds: 180),
        );

      await tester.pumpWidget(
        MaterialApp(
          theme: TerminalTheme.build(),
          home: TerminalPlayerScreen(controller: ctrl),
        ),
      );
      await tester.pumpAndSettle();

      // Queue tab
      await tester.tap(find.text('Sıra (4)'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('SIRA (4) • SIRADA 3'), findsOneWidget);

      final qBtn = find.byKey(const Key('queue_shuffle_btn'));
      expect(qBtn, findsOneWidget);
      await tester.tap(qBtn);
      await tester.pumpAndSettle();
      expect(ctrl.shuffleQueueCalls, 1);
      expect(ctrl.currentTrack?.videoId, 'q0');
      expect(find.text('Sıradaki 3 şarkı karıştırıldı'), findsOneWidget);

      // Now Playing sheet shuffle button
      await tester.tap(find.text('Aktif Şarkı').last);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      final npBtn = find.byKey(const Key('now_playing_shuffle_btn'));
      expect(npBtn, findsOneWidget);
      expect(tester.widget<IconButton>(npBtn).onPressed, isNotNull);

      await tester.tap(npBtn);
      await tester.pumpAndSettle();
      expect(ctrl.shuffleQueueCalls, 2);
      expect(ctrl.currentTrack?.videoId, 'q0');

      // Close sheet and verify disabled state when < 2 upcoming tracks
      await tester.tap(find.byIcon(Icons.keyboard_arrow_down_rounded));
      await tester.pumpAndSettle();
      ctrl.seed(queue: const [t0, t1], currentIndex: 0);
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<OutlinedButton>(find.byKey(const Key('queue_shuffle_btn')))
            .onPressed,
        isNull,
      );
    });

    testWidgets(
        'Artist Profile Karıştır stays consistent across tab switches',
        (tester) async {
      const t1 = Track(videoId: 'a1', title: 'Son 1', artist: 'Test Sanatçı');
      const t2 = Track(videoId: 'a2', title: 'Pop 1', artist: 'Test Sanatçı');
      const t3 = Track(videoId: 'a3', title: 'Tümü 1', artist: 'Test Sanatçı');

      final ctrl = FakePlayerController()
        ..seed(
          discoverArtists: const [
            DiscoverArtist(
              artistId: 'UCart2',
              name: 'Test Sanatçı',
              subtitle: '50 B abone',
            ),
          ],
        );
      ctrl.stubArtistProfile = const ArtistProfile(
        artistId: 'UCart2',
        name: 'Test Sanatçı',
        latestTracks: [t1],
        popularTracks: [t1, t2],
        allTracks: [t2, t3],
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: TerminalTheme.build(),
          home: TerminalPlayerScreen(controller: ctrl),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Test Sanatçı').first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Popüler'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Tümü'));
      await tester.pumpAndSettle();

      expect(find.text('3 şarkı'), findsOneWidget);
      await tester.tap(find.byKey(const Key('artist_shuffle_btn')));
      await tester.pumpAndSettle();

      expect(ctrl.playArtistShuffledCalls, 1);
      expect(
        ctrl.lastPlayedFromList!.map((t) => t.videoId).toSet(),
        equals({'a1', 'a2', 'a3'}),
      );
    });

    testWidgets(
        'Now Playing repeat, sleep timer, and loudness pill fit cleanly on 360px',
        (tester) async {
      tester.view.physicalSize = const Size(360, 780);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final ctrl = FakePlayerController()
        ..seed(
          queue: const [
            Track(
              videoId: 'r1',
              title: 'Tekrar Test',
              artist: 'Sanatçı',
              durationSeconds: 180,
            ),
            Track(
              videoId: 'r2',
              title: 'Sıradaki Şarkı',
              artist: 'Sanatçı',
              durationSeconds: 200,
            ),
            Track(
              videoId: 'r3',
              title: 'Üçüncü Şarkı',
              artist: 'Sanatçı',
              durationSeconds: 210,
            ),
          ],
          currentIndex: 0,
          duration: const Duration(seconds: 180),
        );

      await tester.pumpWidget(
        MaterialApp(
          theme: TerminalTheme.build(),
          home: TerminalPlayerScreen(controller: ctrl),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Tekrar Test').first);
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('now_playing_repeat_btn')), findsOneWidget);
      expect(find.byKey(const Key('now_playing_shuffle_btn')), findsOneWidget);
      expect(find.byKey(const Key('now_playing_sleep_btn')), findsOneWidget);
      expect(find.byKey(const Key('now_playing_loudness_pill')), findsOneWidget);
      expect(tester.takeException(), isNull);

      // Cycle repeat: off -> all -> one -> off
      await tester.tap(find.byKey(const Key('now_playing_repeat_btn')));
      await tester.pumpAndSettle();
      expect(ctrl.repeatMode, equals(RepeatMode.all));

      await tester.tap(find.byKey(const Key('now_playing_repeat_btn')));
      await tester.pumpAndSettle();
      expect(ctrl.repeatMode, equals(RepeatMode.one));

      await tester.tap(find.byKey(const Key('now_playing_repeat_btn')));
      await tester.pumpAndSettle();
      expect(ctrl.repeatMode, equals(RepeatMode.off));

      // Toggle loudness normalization pill
      expect(ctrl.loudnessNormalizationEnabled, isTrue);
      await tester.tap(find.byKey(const Key('now_playing_loudness_pill')));
      await tester.pumpAndSettle();
      expect(ctrl.loudnessNormalizationEnabled, isFalse);

      // Open sleep timer picker, select 15 dk, verify pill, then cancel
      await tester.tap(find.byKey(const Key('now_playing_sleep_btn')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('sleep_opt_15')), findsOneWidget);
      expect(find.byKey(const Key('sleep_opt_30')), findsOneWidget);
      expect(find.byKey(const Key('sleep_opt_45')), findsOneWidget);
      expect(find.byKey(const Key('sleep_opt_60')), findsOneWidget);
      expect(find.byKey(const Key('sleep_opt_eot')), findsOneWidget);

      await tester.tap(find.byKey(const Key('sleep_opt_15')));
      await tester.pumpAndSettle();
      expect(ctrl.hasSleepTimer, isTrue);
      expect(find.byKey(const Key('now_playing_sleep_pill')), findsOneWidget);
      expect(tester.takeException(), isNull);

      await tester.tap(find.byKey(const Key('now_playing_sleep_btn')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('sleep_opt_cancel')), findsOneWidget);
      await tester.tap(find.byKey(const Key('sleep_opt_cancel')));
      await tester.pumpAndSettle();
      expect(ctrl.hasSleepTimer, isFalse);
    });

    testWidgets(
        'Sync sheet displays SAF restore button on 360px and invokes picker',
        (tester) async {
      tester.view.physicalSize = const Size(360, 780);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final ctrl = FakePlayerController()..seed(autoBackupAvailable: true);

      await tester.pumpWidget(
        MaterialApp(
          theme: TerminalTheme.build(),
          home: TerminalPlayerScreen(controller: ctrl),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('header_sync_btn')));
      await tester.pumpAndSettle();

      final safBtn = find.byKey(const Key('saf_restore_btn'));
      expect(safBtn, findsOneWidget);
      expect(find.text('Dosyadan Seç (SAF)'), findsOneWidget);
      await tester.ensureVisible(safBtn);
      await tester.tap(safBtn);
      await tester.pumpAndSettle();

      expect(ctrl.safRestoreCalls, equals(1));
      expect(tester.takeException(), isNull);
    });

    testWidgets('pasting YouTube Music link in Search plays videoId directly',
        (tester) async {
      final ctrl = FakePlayerController();
      await tester.pumpWidget(
        MaterialApp(
          theme: TerminalTheme.build(),
          home: TerminalPlayerScreen(controller: ctrl),
        ),
      );
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byType(TextField).first,
        'https://music.youtube.com/watch?v=dQw4w9WgXcQ',
      );
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await tester.pumpAndSettle();

      expect(ctrl.playVideoIdCalls, equals(1));
      expect(ctrl.lastPlayedVideoId, equals('dQw4w9WgXcQ'));
    });

    test('extractYoutubeVideoId enforces strict https host allowlist and ID format',
        () {
      expect(
        PlayerController.extractYoutubeVideoId(
          'https://youtube.com/watch?v=dQw4w9WgXcQ',
        ),
        equals('dQw4w9WgXcQ'),
      );
      expect(
        PlayerController.extractYoutubeVideoId(
          'https://www.youtube.com/watch?v=abc_123-XYZ&list=PL123',
        ),
        equals('abc_123-XYZ'),
      );
      expect(
        PlayerController.extractYoutubeVideoId(
          'https://m.youtube.com/shorts/shortVid99',
        ),
        equals('shortVid99'),
      );
      expect(
        PlayerController.extractYoutubeVideoId(
          'https://music.youtube.com/watch?v=musicId_12',
        ),
        equals('musicId_12'),
      );
      expect(
        PlayerController.extractYoutubeVideoId(
          'https://www.youtube.com/live/liveId_789',
        ),
        equals('liveId_789'),
      );
      expect(
        PlayerController.extractYoutubeVideoId('https://youtu.be/dQw4w9WgXcQ'),
        equals('dQw4w9WgXcQ'),
      );

      for (final bad in [
        '',
        'http://youtube.com/watch?v=dQw4w9WgXcQ',
        'javascript:alert(1)',
        'file:///sdcard/watch?v=dQw4w9WgXcQ',
        'https://youtube.com@evil.com/watch?v=dQw4w9WgXcQ',
        'https://user:pass@music.youtube.com/watch?v=dQw4w9WgXcQ',
        'https://evil.com/watch?v=dQw4w9WgXcQ',
        'https://evil-youtube.com/watch?v=dQw4w9WgXcQ',
        'https://youtu.be/dQw4w9WgXcQ/extra',
        'https://youtube.com/watch?v=abc',
        'https://youtube.com/watch?v=bad!chars',
        'https://youtube.com/watch?v=dQw4w9WgXcQ\n',
        r'https://youtube.com\watch?v=dQw4w9WgXcQ',
      ]) {
        expect(
          PlayerController.extractYoutubeVideoId(bad),
          isNull,
          reason: 'Should reject "$bad"',
        );
      }
    });

    test('PlayerController repeatMode, sleepTimer, loudness toggle, and playVideoId',
        () async {
      final store = LocalStore(dbPath: inMemoryDatabasePath);
      final ctrl = PlayerController(localStore: store);
      addTearDown(ctrl.dispose);

      // Repeat mode parsing and cycling + pref persistence
      expect(PlayerController.parseRepeatMode(null), equals(RepeatMode.off));
      expect(PlayerController.parseRepeatMode('all'), equals(RepeatMode.all));
      expect(PlayerController.parseRepeatMode('one'), equals(RepeatMode.one));
      expect(PlayerController.parseRepeatMode('bogus'), equals(RepeatMode.off));

      await ctrl.cycleRepeatMode();
      expect(ctrl.repeatMode, equals(RepeatMode.all));
      expect(await store.getPref(PlayerController.prefRepeatMode), 'all');
      await ctrl.cycleRepeatMode();
      expect(ctrl.repeatMode, equals(RepeatMode.one));
      expect(await store.getPref(PlayerController.prefRepeatMode), 'one');
      await ctrl.cycleRepeatMode();
      expect(ctrl.repeatMode, equals(RepeatMode.off));
      expect(await store.getPref(PlayerController.prefRepeatMode), 'off');

      // Loudness normalization toggle + pref persistence
      expect(ctrl.loudnessNormalizationEnabled, isTrue);
      await ctrl.toggleLoudnessNormalization();
      expect(ctrl.loudnessNormalizationEnabled, isFalse);
      expect(
        await store.getPref(PlayerController.prefLoudnessNormalization),
        'false',
      );
      await ctrl.setLoudnessNormalizationEnabled(true);
      expect(ctrl.loudnessNormalizationEnabled, isTrue);
      expect(
        await store.getPref(PlayerController.prefLoudnessNormalization),
        'true',
      );

      // Sleep timer state + ValueListenable
      ctrl.setSleepTimerMinutes(15);
      expect(ctrl.hasSleepTimer, isTrue);
      expect(ctrl.sleepTimerEndOfTrack, isFalse);
      expect(ctrl.sleepTimerRemaining.value, equals(const Duration(minutes: 15)));

      ctrl.setSleepTimerEndOfTrack();
      expect(ctrl.hasSleepTimer, isTrue);
      expect(ctrl.sleepTimerEndOfTrack, isTrue);
      expect(ctrl.sleepTimerRemaining.value, isNull);

      ctrl.cancelSleepTimer();
      expect(ctrl.hasSleepTimer, isFalse);
      expect(ctrl.sleepTimerEndOfTrack, isFalse);

      // playVideoId rejects invalid IDs
      expect(await ctrl.playVideoId('bad'), isFalse);
      expect(await ctrl.playVideoId('https://evil.com/x'), isFalse);
      expect(await ctrl.playVideoId('abc;drop'), isFalse);
    });

    test(
        'PlayerController SponsorBlock mode cycling, pref persistence, and auto-skip no-loop',
        () async {
      const videoId = 'dQw4w9WgXcQ';
      final sbJson = jsonEncode([
        {
          'videoID': videoId,
          'segments': [
            {
              'UUID': 'seg-uuid-1',
              'category': 'sponsor',
              'segment': [10.0, 25.0],
            },
          ],
        },
      ]);
      final fakeHttp = _FakeSbHttpClient(sbJson);
      final sbService = SponsorBlockService(httpClient: fakeHttp);
      final store = LocalStore(dbPath: inMemoryDatabasePath);
      final ctrl = PlayerController(
        localStore: store,
        sponsorBlockService: sbService,
      )..toggleAutoRadio();
      addTearDown(ctrl.dispose);

      // Default mode is prompt; cycle prompt -> auto -> off -> prompt
      expect(ctrl.sponsorBlockMode, equals(SponsorBlockMode.prompt));
      await ctrl.cycleSponsorBlockMode();
      expect(ctrl.sponsorBlockMode, equals(SponsorBlockMode.auto));
      expect(
        await store.getPref(PlayerController.prefSponsorBlockMode),
        equals('auto'),
      );
      await ctrl.cycleSponsorBlockMode();
      expect(ctrl.sponsorBlockMode, equals(SponsorBlockMode.off));
      expect(
        await store.getPref(PlayerController.prefSponsorBlockMode),
        equals('off'),
      );
      await ctrl.cycleSponsorBlockMode();
      expect(ctrl.sponsorBlockMode, equals(SponsorBlockMode.prompt));
      expect(
        await store.getPref(PlayerController.prefSponsorBlockMode),
        equals('prompt'),
      );

      // AudioCache max MB pref persistence
      expect(ctrl.audioCacheMaxMb, equals(500));
      expect(PlayerController.parseAudioCacheMaxMb(null), equals(500));
      expect(PlayerController.parseAudioCacheMaxMb('200'), equals(200));
      expect(PlayerController.parseAudioCacheMaxMb('0'), equals(0));
      expect(PlayerController.parseAudioCacheMaxMb('-5'), equals(500));
      expect(PlayerController.parseAudioCacheMaxMb('bad'), equals(500));
      await ctrl.setAudioCacheMaxMb(200);
      expect(ctrl.audioCacheMaxMb, equals(200));
      expect(
        await store.getPref(PlayerController.prefAudioCacheMaxMb),
        equals('200'),
      );
      await ctrl.setAudioCacheMaxMb(0);
      expect(ctrl.audioCacheMaxMb, equals(0));
      expect(await ctrl.cacheCurrentTrack(), isFalse);
      await ctrl.clearAudioCache();
      expect(ctrl.audioCacheBytes, equals(0));

      // Trigger track start (unawaited SB fetch will populate segments)
      await ctrl.playTrack(
        const Track(
          videoId: videoId,
          title: 'SB Test Track',
          artist: 'Artist',
          durationSeconds: 180,
        ),
      );
      // Let unawaited SB HTTP request complete
      await Future<void>.delayed(const Duration(milliseconds: 50));

      // Prompt mode exposes activeSkipSegment without spamming notifyListeners
      var notifyCount = 0;
      ctrl.addListener(() => notifyCount++);
      ctrl.debugHandlePosition(const Duration(milliseconds: 12200));
      expect(ctrl.activeSkipSegment.value, isNotNull);
      expect(ctrl.activeSkipSegment.value!.uuid, equals('seg-uuid-1'));
      final countAfterEnter = notifyCount;
      ctrl.debugHandlePosition(const Duration(milliseconds: 12500));
      expect(notifyCount, equals(countAfterEnter));

      // Dismiss hides segment and prevents re-showing same UUID
      ctrl.dismissActiveSegment();
      expect(ctrl.activeSkipSegment.value, isNull);
      ctrl.debugHandlePosition(const Duration(milliseconds: 14000));
      expect(ctrl.activeSkipSegment.value, isNull);

      // Verify auto mode skips once per UUID (never loops!)
      final autoStore = LocalStore(dbPath: inMemoryDatabasePath);
      final autoSb = SponsorBlockService(httpClient: _FakeSbHttpClient(sbJson));
      final autoCtrl = PlayerController(
        localStore: autoStore,
        sponsorBlockService: autoSb,
      )..toggleAutoRadio();
      addTearDown(autoCtrl.dispose);
      await autoCtrl.setSponsorBlockMode(SponsorBlockMode.auto);
      await autoCtrl.playTrack(
        const Track(
          videoId: videoId,
          title: 'Auto SB Track',
          artist: 'Artist',
          durationSeconds: 180,
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));
      autoCtrl.debugHandlePosition(const Duration(seconds: 12));
      expect(autoCtrl.activeSkipSegment.value, isNull);
      expect(autoCtrl.statusMessage, contains('otomatik atlandı'));
      // Re-emitting a position inside the same segment must NOT re-trigger
      autoCtrl.debugHandlePosition(const Duration(seconds: 13));
      expect(autoCtrl.activeSkipSegment.value, isNull);
    });

    testWidgets(
        'SponsorBlock prompt pill skips and dismisses cleanly on 360px screen',
        (tester) async {
      tester.view.physicalSize = const Size(360, 780);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final ctrl = FakePlayerController()
        ..seed(
          queue: const [
            Track(
              videoId: 'sb1',
              title: 'Intro Şarkısı',
              artist: 'Sanatçı',
              durationSeconds: 200,
            ),
          ],
          currentIndex: 0,
          duration: const Duration(seconds: 200),
        );

      await tester.pumpWidget(
        MaterialApp(
          theme: TerminalTheme.build(),
          home: TerminalPlayerScreen(controller: ctrl),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('sponsorblock_skip_pill')), findsNothing);

      // Show prompt pill -> tap Atla -> seeks to seg.end & hides pill
      ctrl.setActiveSkipSegment(
        const SkipSegment(
          uuid: 'u1',
          category: 'sponsor',
          start: Duration(seconds: 10),
          end: Duration(seconds: 35),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('sponsorblock_skip_pill')), findsOneWidget);
      expect(find.text('Atla'), findsOneWidget);
      expect(tester.takeException(), isNull);

      await tester.tap(find.byKey(const Key('sponsorblock_skip_btn')));
      await tester.pumpAndSettle();

      expect(ctrl.skipSegmentCalls, equals(1));
      expect(ctrl.lastSeek, equals(const Duration(seconds: 35)));
      expect(find.byKey(const Key('sponsorblock_skip_pill')), findsNothing);

      // Show another segment -> tap X -> dismisses without seeking
      final prevSeek = ctrl.lastSeek;
      ctrl.setActiveSkipSegment(
        const SkipSegment(
          uuid: 'u2',
          category: 'music_offtopic',
          start: Duration(seconds: 50),
          end: Duration(seconds: 70),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('sponsorblock_skip_pill')), findsOneWidget);

      await tester.tap(find.byKey(const Key('sponsorblock_dismiss_btn')));
      await tester.pumpAndSettle();

      expect(ctrl.dismissSegmentCalls, equals(1));
      expect(ctrl.lastSeek, equals(prevSeek));
      expect(find.byKey(const Key('sponsorblock_skip_pill')), findsNothing);
    });

    testWidgets(
        'Settings SponsorBlock selector and Offline AudioCache controls fit on 360px',
        (tester) async {
      tester.view.physicalSize = const Size(360, 780);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final ctrl = FakePlayerController()
        ..seedCacheState(maxMb: 500, bytes: 120 * 1024 * 1024);

      await tester.pumpWidget(
        MaterialApp(
          theme: TerminalTheme.build(),
          home: TerminalPlayerScreen(controller: ctrl),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('header_settings_btn')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('settings_sponsorblock_card')), findsOneWidget);
      expect(find.byKey(const Key('settings_cache_tile')), findsOneWidget);
      expect(find.text('120 MB / 500 MB'), findsOneWidget);
      expect(tester.takeException(), isNull);

      // SponsorBlock mode switches: off -> auto -> prompt
      await tester.tap(find.byKey(const Key('settings_sb_off')));
      await tester.pumpAndSettle();
      expect(ctrl.sponsorBlockMode, equals(SponsorBlockMode.off));

      await tester.tap(find.byKey(const Key('settings_sb_auto')));
      await tester.pumpAndSettle();
      expect(ctrl.sponsorBlockMode, equals(SponsorBlockMode.auto));

      await tester.tap(find.byKey(const Key('settings_sb_prompt')));
      await tester.pumpAndSettle();
      expect(ctrl.sponsorBlockMode, equals(SponsorBlockMode.prompt));

      // AudioCache limit selector updates display
      final limit1024 = find.byKey(const Key('settings_cache_limit_1024'));
      await tester.ensureVisible(limit1024);
      await tester.pumpAndSettle();
      await tester.tap(limit1024);
      await tester.pumpAndSettle();
      expect(ctrl.audioCacheMaxMb, equals(1024));
      expect(find.text('120 MB / 1 GB'), findsOneWidget);

      final limit200 = find.byKey(const Key('settings_cache_limit_200'));
      await tester.ensureVisible(limit200);
      await tester.tap(limit200);
      await tester.pumpAndSettle();
      expect(ctrl.audioCacheMaxMb, equals(200));
      expect(find.text('120 MB / 200 MB'), findsOneWidget);

      // Clear cache button resets usage
      final clearBtn = find.byKey(const Key('settings_cache_clear_btn'));
      await tester.ensureVisible(clearBtn);
      await tester.tap(clearBtn);
      await tester.pumpAndSettle();
      expect(ctrl.clearAudioCacheCalls, equals(1));
      expect(find.text('0 MB / 200 MB'), findsOneWidget);

      // Disable cache limit (0 MB -> Kapalı)
      final limit0 = find.byKey(const Key('settings_cache_limit_0'));
      await tester.ensureVisible(limit0);
      await tester.tap(limit0);
      await tester.pumpAndSettle();
      expect(ctrl.audioCacheMaxMb, equals(0));
      expect(find.text('0 MB • Kapalı'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'Now Playing cache button and synced/plain/empty LRCLIB lyrics modal on 360px',
        (tester) async {
      tester.view.physicalSize = const Size(360, 780);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final ctrl = FakePlayerController()
        ..seed(
          queue: const [
            Track(
              videoId: 'lyr1',
              title: 'Sözler Test',
              artist: 'Test Sanatçı',
              durationSeconds: 180,
            ),
          ],
          currentIndex: 0,
          duration: const Duration(seconds: 180),
        );
      ctrl.stubLyricsResult = const LyricsResult(
        trackTitle: 'Sözler Test',
        artistName: 'Test Sanatçı',
        syncedLines: [
          LyricLine(time: Duration(seconds: 0), text: 'İlk satır'),
          LyricLine(time: Duration(seconds: 15), text: 'İkinci satır'),
          LyricLine(time: Duration(seconds: 30), text: 'Üçüncü satır'),
        ],
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: TerminalTheme.build(),
          home: TerminalPlayerScreen(controller: ctrl),
        ),
      );
      await tester.pumpAndSettle();

      // Open Now Playing
      await tester.tap(find.text('Sözler Test').first);
      await tester.pumpAndSettle();

      // Cache button toggles Önbelleğe Kaydet -> Çevrimdışı Hazır
      final cacheBtn = find.byKey(const Key('now_playing_cache_btn'));
      expect(cacheBtn, findsOneWidget);
      expect(find.text('Önbelleğe Kaydet'), findsOneWidget);
      await tester.ensureVisible(cacheBtn);
      await tester.pumpAndSettle();
      await tester.tap(cacheBtn);
      await tester.pumpAndSettle();
      expect(ctrl.cacheCurrentTrackCalls, equals(1));
      expect(find.text('Çevrimdışı Hazır'), findsOneWidget);

      // Synced lyrics modal opens on pure #000000 AMOLED background
      final lyricsBtn = find.byKey(const Key('now_playing_lyrics_btn'));
      expect(lyricsBtn, findsOneWidget);
      await tester.ensureVisible(lyricsBtn);
      await tester.pumpAndSettle();
      await tester.tap(lyricsBtn);
      await tester.pumpAndSettle();

      expect(ctrl.fetchLyricsCalls, equals(1));
      final modalContainer = tester.widget<Container>(
        find.byKey(const Key('lyrics_modal_sheet')),
      );
      expect(modalContainer.color, equals(const Color(0xFF000000)));
      expect(find.text('SENKRON'), findsOneWidget);
      expect(find.text('İlk satır'), findsOneWidget);
      expect(find.text('İkinci satır'), findsOneWidget);
      expect(tester.takeException(), isNull);

      // Advance position -> highlights active synced line smoothly
      ctrl.debugHandlePosition(const Duration(seconds: 18));
      await tester.pumpAndSettle();

      final activeText = tester.widget<Text>(find.text('İkinci satır'));
      final inactiveText = tester.widget<Text>(find.text('Üçüncü satır'));
      expect(activeText.style?.color, equals(TerminalTheme.accent));
      expect(activeText.style?.fontWeight, equals(FontWeight.w700));
      expect(inactiveText.style?.color, equals(TerminalTheme.textSecondary));

      // Close and reopen with plain lyrics fallback
      await tester.tap(find.byTooltip('Kapat').last);
      await tester.pumpAndSettle();

      ctrl.stubLyricsResult = const LyricsResult(
        trackTitle: 'Sözler Test',
        artistName: 'Test Sanatçı',
        syncedLines: [],
        plainLyrics: 'Düz metin satır bir\nDüz metin satır iki',
      );
      await tester.tap(find.byKey(const Key('now_playing_lyrics_btn')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('lyrics_plain_view')), findsOneWidget);
      expect(find.text('DÜZ METİN'), findsOneWidget);
      expect(find.text('Düz metin satır bir\nDüz metin satır iki'), findsOneWidget);

      // Close and reopen with empty lyrics state
      await tester.tap(find.byTooltip('Kapat').last);
      await tester.pumpAndSettle();

      ctrl.stubLyricsResult = null;
      await tester.tap(find.byKey(const Key('now_playing_lyrics_btn')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('lyrics_empty_state')), findsOneWidget);
      expect(find.text('Şarkı sözü bulunamadı'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}

class _FakeSbHttpClient extends http.BaseClient {
  final String body;
  Uri? lastRequestUri;

  _FakeSbHttpClient(this.body);

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    lastRequestUri = request.url;
    return http.StreamedResponse(
      Stream<List<int>>.value(utf8.encode(body)),
      200,
      headers: const {'content-type': 'application/json'},
    );
  }
}

class _StubSignatureUpdateService extends UpdateService {
  final String cachedPath;
  final ApkSignatureCheck signatureResult;
  final Future<void> Function() onInstall;

  const _StubSignatureUpdateService({
    required this.cachedPath,
    required this.signatureResult,
    required this.onInstall,
  });

  @override
  Future<String?> getVerifiedCachedApkPath({
    required String? filePath,
    required String? cachedVersion,
    required String? cachedSha256,
    required UpdateInfo latestInfo,
  }) async {
    return filePath == cachedPath ? cachedPath : null;
  }

  @override
  Future<ApkSignatureCheck> checkApkSignatureMatch(String apkPath) async {
    return signatureResult;
  }

  @override
  Future<void> installApk(String filePath, {String? expectedSha256}) async {
    await onInstall();
  }
}
