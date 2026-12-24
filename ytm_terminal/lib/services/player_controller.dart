import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:audio_service/audio_service.dart';
import 'package:audio_session/audio_session.dart';
import 'package:flutter/foundation.dart';
import 'package:just_audio/just_audio.dart';

import '../models/track.dart';
import 'audio_cache_service.dart';
import 'google_sync_service.dart';
import 'local_store.dart';
import 'lyrics_service.dart';
import 'sponsorblock_service.dart';
import 'stream_service.dart';
import 'update_service.dart';
import 'ytm_client.dart';

/// Background audio handler for Android lock-screen and notification controls.
class TerminalAudioHandler extends BaseAudioHandler with SeekHandler {
  final AudioPlayer player;
  final Future<void> Function() onSkipNext;
  final Future<void> Function() onSkipPrevious;
  late final StreamSubscription<PlaybackEvent> _playbackEventSub;

  TerminalAudioHandler({
    required this.player,
    required this.onSkipNext,
    required this.onSkipPrevious,
  }) {
    _playbackEventSub = player.playbackEventStream.listen(
      (event) {
        playbackState.add(_transformEvent(event));
      },
      onError: (Object _, StackTrace __) {},
    );
  }

  Future<void> dispose() => _playbackEventSub.cancel();

  void setTrack(Track track) {
    mediaItem.add(MediaItem(
      id: track.videoId,
      title: track.title,
      artist: track.artist,
      duration: track.durationSeconds != null
          ? Duration(seconds: track.durationSeconds!)
          : null,
    ));
  }

  PlaybackState _transformEvent(PlaybackEvent event) {
    return PlaybackState(
      controls: [
        MediaControl.skipToPrevious,
        if (player.playing) MediaControl.pause else MediaControl.play,
        MediaControl.skipToNext,
      ],
      systemActions: const {
        MediaAction.seek,
        MediaAction.seekForward,
        MediaAction.seekBackward,
      },
      androidCompactActionIndices: const [0, 1, 2],
      processingState: const {
        ProcessingState.idle: AudioProcessingState.idle,
        ProcessingState.loading: AudioProcessingState.loading,
        ProcessingState.buffering: AudioProcessingState.buffering,
        ProcessingState.ready: AudioProcessingState.ready,
        ProcessingState.completed: AudioProcessingState.completed,
      }[player.processingState]!,
      playing: player.playing,
      updatePosition: player.position,
      bufferedPosition: player.bufferedPosition,
      speed: player.speed,
      queueIndex: event.currentIndex,
    );
  }

  @override
  Future<void> play() => player.play();

  @override
  Future<void> pause() => player.pause();

  @override
  Future<void> seek(Duration position) => player.seek(position);

  @override
  Future<void> skipToNext() => onSkipNext();

  @override
  Future<void> skipToPrevious() => onSkipPrevious();

  @override
  Future<void> stop() => player.stop();
}

/// Internal HTTP exception used to distinguish 404 from transient failures.
class _GithubHttpException implements Exception {
  final int statusCode;
  final String message;

  const _GithubHttpException(this.statusCode, this.message);

  @override
  String toString() => message;
}

/// Queue repeat behavior on natural track completion.
enum RepeatMode {
  off,
  all,
  one,
}

/// Central state & playback controller for the AMOLED terminal player.
class PlayerController extends ChangeNotifier {
  static const String prefRepeatMode = 'repeat_mode';
  static const String prefLoudnessNormalization =
      'loudness_normalization_enabled';
  static const String prefSponsorBlockMode = 'sponsorblock_mode';
  static const String prefAudioCacheMaxMb = 'audio_cache_max_mb';
  static const int defaultAudioCacheMaxMb = 500;
  static const List<int> audioCacheLimitOptionsMb = [0, 200, 500, 1024];
  static final RegExp youtubeVideoIdRegex = RegExp(r'^[A-Za-z0-9_-]{6,32}$');
  static const Set<String> _allowedYoutubeHosts = {
    'youtube.com',
    'www.youtube.com',
    'm.youtube.com',
    'music.youtube.com',
    'youtu.be',
  };
  static final RegExp _gistIdRegex = RegExp(r'^[a-fA-F0-9]{1,64}$');
  static final RegExp _lanPinRegex = RegExp(r'^\d{4,8}$');
  static final RegExp _tokenWhitespaceRegex = RegExp(r'[\s\x00-\x1f\x7f]');
  static final RegExp _urlRedactionRegex = RegExp(r'https?://[^\s)\]>]+');
  static final RegExp _bearerRedactionRegex =
      RegExp(r'Bearer\s+[A-Za-z0-9._~+/=-]+', caseSensitive: false);
  static final RegExp _ghTokenRedactionRegex =
      RegExp(r'gh[pousr]_[A-Za-z0-9_]+|github_pat_[A-Za-z0-9_]+');
  static final RegExp _winPathRedactionRegex =
      RegExp(r'[A-Za-z]:\\[^\s"<>|]+');
  static final RegExp _unixPathRedactionRegex =
      RegExp(r'/(?:data|storage|sdcard|cache|tmp|var|home|Users)/[^\s"<>|]+');

  final YtmClient ytmClient;
  final StreamService streamService;
  final LocalStore localStore;
  final GoogleSyncService googleSyncService;
  final SecureVault _secureVault;
  final UpdateService updateService;
  final SponsorBlockService sponsorBlockService;
  final AudioCacheService audioCacheService;
  final LyricsService lyricsService;
  final AudioPlayer _player;

  TerminalAudioHandler? _audioHandler;
  StreamSubscription<Duration>? _posSub;
  StreamSubscription<Duration?>? _durSub;
  StreamSubscription<PlayerState>? _stateSub;
  StreamSubscription<PlaybackEvent>? _eventSub;

  static const Duration backupDebounceDuration = Duration(seconds: 2);

  bool _disposed = false;
  Timer? _backupDebounceTimer;
  bool _hasPendingBackupRestore = false;
  bool _autoBackupAvailable = DeviceBackupService.isSupported;
  int _playGeneration = 0;
  int _prefetchGeneration = 0;
  int _completedGeneration = -1;
  int _recoveredGeneration = -1;
  bool _isLoadingSource = false;
  bool _isAppendingRadio = false;
  String? _prefetchedVideoId;
  bool? _prefetchedLowDataMode;
  UpdateInfo? _availableUpdate;
  GoogleSyncStatus? _googleSyncStatus;

  List<Track> _queue = [];
  int _currentIndex = -1;
  List<Track> _recommendations = [];
  List<Track> _discoverTrending = [];
  List<Track> _discoverNewReleases = [];
  List<DiscoverArtist> _discoverArtists = [];
  String _activeDiscoverGenre = 'Tümü';
  bool _isLoadingDiscover = false;
  List<Track> _searchResults = [];
  List<FollowedArtist> _searchArtists = [];
  List<Track> _favorites = [];
  List<Track> _history = [];
  List<UserPlaylist> _playlists = [];
  List<FollowedArtist> _followedArtists = [];
  List<BlockedArtist> _blockedArtists = [];
  List<Track> _followedLatestTracks = [];
  List<FollowedArtist> _artistSearchResults = [];

  Duration _position = Duration.zero;
  Duration _lastNotifiedPosition = Duration.zero;
  int _lastNotifiedPositionSec = -1;
  final ValueNotifier<Duration> _positionNotifier =
      ValueNotifier<Duration>(Duration.zero);
  Duration _duration = Duration.zero;
  bool _isPlaying = false;
  bool _isBuffering = false;
  bool _isLoadingList = false;
  bool _isLoadingArtists = false;
  bool _autoRadio = true;
  bool _lowDataMode = false;
  RepeatMode _repeatMode = RepeatMode.off;
  bool _loudnessNormalizationEnabled = true;
  double? _currentLoudnessDb;
  double _appliedVolume = 1.0;
  Timer? _sleepTimer;
  DateTime? _sleepTimerDeadline;
  bool _sleepTimerEndOfTrack = false;
  final ValueNotifier<Duration?> _sleepTimerRemainingNotifier =
      ValueNotifier<Duration?>(null);
  SponsorBlockMode _sponsorBlockMode = SponsorBlockMode.prompt;
  List<SkipSegment> _currentSkipSegments = const [];
  final Set<String> _skippedSegmentUuids = <String>{};
  final ValueNotifier<SkipSegment?> _activeSkipSegmentNotifier =
      ValueNotifier<SkipSegment?>(null);
  int _audioCacheMaxMb = defaultAudioCacheMaxMb;
  int _audioCacheBytes = 0;
  bool _isCurrentTrackCached = false;
  bool _isCachingTrack = false;
  double _cacheDownloadProgress = 0.0;
  String? _statusMessage;
  String? _currentAudioQualityLabel;

  PlayerController({
    YtmClient? ytmClient,
    StreamService? streamService,
    LocalStore? localStore,
    GoogleSyncService? googleSyncService,
    SecureVault? secureVault,
    UpdateService? updateService,
    SponsorBlockService? sponsorBlockService,
    AudioCacheService? audioCacheService,
    LyricsService? lyricsService,
    AudioPlayer? player,
  })  : ytmClient = ytmClient ?? YtmClient(),
        streamService = streamService ?? StreamService(),
        localStore = localStore ?? LocalStore(),
        googleSyncService = googleSyncService ?? GoogleSyncService(),
        _secureVault = secureVault ?? (googleSyncService?.vault ?? InMemorySecureVault()),
        updateService = updateService ?? UpdateService(),
        sponsorBlockService = sponsorBlockService ?? SponsorBlockService(),
        audioCacheService = audioCacheService ?? AudioCacheService(),
        lyricsService = lyricsService ?? LyricsService(),
        _player = player ??
            AudioPlayer(
              audioLoadConfiguration: const AudioLoadConfiguration(
                androidLoadControl: AndroidLoadControl(
                  minBufferDuration: Duration(seconds: 15),
                  maxBufferDuration: Duration(seconds: 35),
                  bufferForPlaybackDuration: Duration(milliseconds: 500),
                  bufferForPlaybackAfterRebufferDuration: Duration(seconds: 3),
                ),
              ),
            );

  @override
  void notifyListeners() {
    if (!_disposed) {
      super.notifyListeners();
    }
  }

  List<Track> get queue => List.unmodifiable(_queue);
  int get currentIndex => _currentIndex;
  Track? get currentTrack =>
      (_currentIndex >= 0 && _currentIndex < _queue.length)
          ? _queue[_currentIndex]
          : null;
  List<Track> get recommendations => List.unmodifiable(
        _recommendations.where((t) => !isTrackBlocked(t)),
      );
  List<Track> get discoverTrending => List.unmodifiable(
        _discoverTrending.where((t) => !isTrackBlocked(t)),
      );
  List<Track> get discoverNewReleases => List.unmodifiable(
        _discoverNewReleases.where((t) => !isTrackBlocked(t)),
      );
  List<DiscoverArtist> get discoverArtists => List.unmodifiable(
        _discoverArtists.where(
          (a) => !isArtistBlocked(artistId: a.artistId, artistName: a.name),
        ),
      );
  String get activeDiscoverGenre => _activeDiscoverGenre;
  bool get isLoadingDiscover => _isLoadingDiscover;
  List<Track> get searchResults => List.unmodifiable(
        _searchResults.where((t) => !isTrackBlocked(t)),
      );
  List<FollowedArtist> get searchArtistsResults => List.unmodifiable(
        _searchArtists.where(
          (a) => !isArtistBlocked(artistId: a.artistId, artistName: a.name),
        ),
      );
  List<Track> get favorites => List.unmodifiable(_favorites);
  List<Track> get history => List.unmodifiable(_history);
  List<UserPlaylist> get playlists => List.unmodifiable(_playlists);
  List<FollowedArtist> get followedArtists =>
      List.unmodifiable(_followedArtists);
  List<BlockedArtist> get blockedArtists =>
      List.unmodifiable(_blockedArtists);
  List<Track> get followedLatestTracks => List.unmodifiable(
        _followedLatestTracks.where((t) => !isTrackBlocked(t)),
      );
  List<FollowedArtist> get artistSearchResults => List.unmodifiable(
        _artistSearchResults.where(
          (a) => !isArtistBlocked(artistId: a.artistId, artistName: a.name),
        ),
      );

  Duration get position => _position;
  ValueListenable<Duration> get positionListenable => _positionNotifier;
  Duration get duration => _duration;
  bool get isPlaying => _isPlaying;
  bool get isBuffering => _isBuffering;
  bool get isLoadingList => _isLoadingList;
  bool get isLoadingArtists => _isLoadingArtists;
  bool get autoRadio => _autoRadio;
  bool get lowDataMode => _lowDataMode;
  RepeatMode get repeatMode => _repeatMode;
  bool get loudnessNormalizationEnabled => _loudnessNormalizationEnabled;
  double? get currentLoudnessDb => _currentLoudnessDb;
  bool get sleepTimerEndOfTrack => _sleepTimerEndOfTrack;
  ValueListenable<Duration?> get sleepTimerRemaining =>
      _sleepTimerRemainingNotifier;
  bool get hasSleepTimer =>
      _sleepTimerEndOfTrack || _sleepTimerRemainingNotifier.value != null;
  SponsorBlockMode get sponsorBlockMode => _sponsorBlockMode;
  ValueListenable<SkipSegment?> get activeSkipSegment =>
      _activeSkipSegmentNotifier;
  int get audioCacheMaxMb => _audioCacheMaxMb;
  int get audioCacheBytes => _audioCacheBytes;
  bool get isCurrentTrackCached => _isCurrentTrackCached;
  bool get isCachingCurrentTrack => _isCachingTrack;
  double get cacheDownloadProgress => _cacheDownloadProgress;
  String? get statusMessage => _statusMessage;
  String? get currentAudioQualityLabel => _currentAudioQualityLabel;
  UpdateInfo? get availableUpdate => _availableUpdate;
  GoogleSyncStatus? get googleSyncStatus => _googleSyncStatus;
  bool get isGoogleSyncConnected => _googleSyncStatus?.isConnected ?? false;
  bool get hasPendingBackupRestore => _hasPendingBackupRestore;
  bool get autoBackupAvailable => _autoBackupAvailable;

  Future<void> init() async {
    try {
      final session = await AudioSession.instance;
      await session.configure(const AudioSessionConfiguration.music());
    } catch (_) {
      // AudioSession may be unavailable in tests or unsupported platforms.
    }

    if (Platform.isAndroid) {
      try {
        _audioHandler = await AudioService.init(
          builder: () => TerminalAudioHandler(
            player: _player,
            onSkipNext: next,
            onSkipPrevious: previous,
          ),
          config: const AudioServiceConfig(
            androidNotificationChannelId: 'com.ytmterminal.channel.audio',
            androidNotificationChannelName: 'YTM Terminal Playback',
            androidNotificationOngoing: true,
            androidStopForegroundOnPause: true,
          ),
        );
      } catch (_) {
        // Continue with direct AudioPlayer if notification service fails on device.
      }
    }

    _posSub = _player.positionStream.listen(_handlePositionTick);
    _durSub = _player.durationStream.listen((dur) {
      if (dur != null && dur != _duration) {
        _duration = dur;
        notifyListeners();
      }
    });
    _stateSub = _player.playerStateStream.listen(
      (state) {
        final nextPlaying = state.playing;
        final nextBuffering = state.processingState == ProcessingState.loading ||
            state.processingState == ProcessingState.buffering;
        final shouldComplete = state.processingState == ProcessingState.completed &&
            _completedGeneration != _playGeneration;
        final changed = nextPlaying != _isPlaying ||
            nextBuffering != _isBuffering ||
            shouldComplete;
        _isPlaying = nextPlaying;
        _isBuffering = nextBuffering;
        if (shouldComplete) {
          _completedGeneration = _playGeneration;
          unawaited(_handleTrackCompleted());
        }
        if (changed) {
          notifyListeners();
        }
      },
      onError: _handleAsyncPlaybackError,
    );
    _eventSub = _player.playbackEventStream.listen(
      (_) {},
      onError: (Object err, StackTrace st) {
        _handleAsyncPlaybackError(err);
      },
    );

    // Pre-warm guest visitorData, TLS connection, and local proxy immediately.
    unawaited(streamService.warmUp());
    await _loadPlaybackPrefs();
    unawaited(refreshAudioCacheState());
    await refreshLibrary();
    await _checkPendingDeviceBackup();
    await _migrateLegacyGithubToken();
    await loadRecommendations();
    unawaited(loadDiscoverFeed());
    unawaited(_refreshGoogleSyncStatusSilently());
    unawaited(checkForUpdatesSilently());
  }

  Future<void> _checkPendingDeviceBackup() async {
    try {
      _autoBackupAvailable = DeviceBackupService.isSupported;
      if (!_autoBackupAvailable) return;
      final isEmpty = await localStore.isLibraryEmpty();
      if (!isEmpty) return;
      final hasBackup = await DeviceBackupService.hasLibraryBackup();
      if (_disposed) return;
      if (hasBackup) {
        _hasPendingBackupRestore = true;
        notifyListeners();
      }
    } catch (_) {
      // Non-fatal: device backup channel may be unavailable in tests or older Android.
    }
  }

  void dismissPendingBackupRestore() {
    if (!_hasPendingBackupRestore) return;
    _hasPendingBackupRestore = false;
    notifyListeners();
  }

  void _scheduleDeviceBackup() {
    if (_disposed) return;
    _backupDebounceTimer?.cancel();
    _backupDebounceTimer = Timer(backupDebounceDuration, () {
      if (_disposed) return;
      unawaited(backupLibraryNow());
    });
  }

  /// Exports strictly non-sensitive library data (favorites, followed/blocked
  /// artists, and playlists) to the Android Downloads backup file.
  /// Never includes tokens, Google credentials, or passphrases.
  Future<bool> backupLibraryNow() async {
    if (_disposed) return false;
    try {
      final snapshot = await localStore.exportSyncSnapshot();
      final rawJson = jsonEncode(snapshot);
      return await DeviceBackupService.saveLibraryBackup(rawJson);
    } catch (_) {
      return false;
    }
  }

  Future<void> _loadPlaybackPrefs() async {
    try {
      final rawRepeat = (await localStore.getPref(prefRepeatMode))?.trim();
      _repeatMode = parseRepeatMode(rawRepeat);
      final rawNorm =
          (await localStore.getPref(prefLoudnessNormalization))?.trim();
      if (rawNorm != null && rawNorm.isNotEmpty) {
        _loudnessNormalizationEnabled = UpdateService.parseBoolPref(
          rawNorm,
          defaultValue: true,
        );
      }
      final rawSb = (await localStore.getPref(prefSponsorBlockMode))?.trim();
      _sponsorBlockMode = parseSponsorBlockMode(rawSb);
      final rawCacheMb =
          (await localStore.getPref(prefAudioCacheMaxMb))?.trim();
      _audioCacheMaxMb = parseAudioCacheMaxMb(rawCacheMb);
      await audioCacheService.setMaxBytes(_audioCacheMaxMb * 1024 * 1024);
    } catch (_) {
      // Non-fatal: keep defaults if prefs read fails.
    }
  }

  static int parseAudioCacheMaxMb(String? raw) {
    if (raw == null || raw.trim().isEmpty) return defaultAudioCacheMaxMb;
    final parsed = int.tryParse(raw.trim());
    if (parsed == null || parsed < 0) return defaultAudioCacheMaxMb;
    return parsed;
  }

  void _handlePositionTick(Duration pos) {
    _position = pos;
    if (!_disposed) {
      _positionNotifier.value = pos;
      _updateSponsorBlockForPosition(pos);
    }
    final sec = pos.inSeconds;
    if (pos == Duration.zero ||
        sec != _lastNotifiedPositionSec ||
        (pos - _lastNotifiedPosition).abs() >= const Duration(seconds: 1)) {
      _lastNotifiedPosition = pos;
      _lastNotifiedPositionSec = sec;
      notifyListeners();
    }
  }

  @visibleForTesting
  void debugHandlePosition(Duration pos) => _handlePositionTick(pos);

  void _resetSponsorBlockForTrack() {
    _currentSkipSegments = const [];
    _skippedSegmentUuids.clear();
    if (!_disposed && _activeSkipSegmentNotifier.value != null) {
      _activeSkipSegmentNotifier.value = null;
    }
  }

  Future<void> _fetchSponsorBlockSegmentsAsync(String videoId, int gen) async {
    if (_disposed || _sponsorBlockMode == SponsorBlockMode.off) return;
    try {
      final segments = await sponsorBlockService.fetchSegments(videoId);
      if (_disposed || gen != _playGeneration) return;
      _currentSkipSegments = segments;
      _updateSponsorBlockForPosition(_position);
    } catch (_) {
      // SponsorBlock is fail-open; never interrupt playback.
    }
  }

  void _updateSponsorBlockForPosition(Duration pos) {
    if (_disposed ||
        _sponsorBlockMode == SponsorBlockMode.off ||
        _currentSkipSegments.isEmpty ||
        currentTrack == null) {
      if (_activeSkipSegmentNotifier.value != null) {
        _activeSkipSegmentNotifier.value = null;
      }
      return;
    }
    final seg = SponsorBlockService.activeSegmentAt(
      _currentSkipSegments,
      pos,
      _skippedSegmentUuids,
    );
    if (seg == null) {
      if (_activeSkipSegmentNotifier.value != null) {
        _activeSkipSegmentNotifier.value = null;
      }
      return;
    }
    if (_sponsorBlockMode == SponsorBlockMode.auto) {
      // Mark UUID before seeking so auto-skip runs at most once per segment.
      _skippedSegmentUuids.add(seg.uuid);
      if (_activeSkipSegmentNotifier.value != null) {
        _activeSkipSegmentNotifier.value = null;
      }
      _statusMessage = '${seg.displayLabel} otomatik atlandı';
      unawaited(_player.seek(seg.end).catchError((_) {}));
      return;
    }
    if (_activeSkipSegmentNotifier.value != seg) {
      _activeSkipSegmentNotifier.value = seg;
    }
  }

  Future<void> setSponsorBlockMode(SponsorBlockMode mode) async {
    _sponsorBlockMode = mode;
    final label = switch (mode) {
      SponsorBlockMode.off => 'Kapalı',
      SponsorBlockMode.prompt => 'Sor',
      SponsorBlockMode.auto => 'Otomatik',
    };
    _statusMessage = 'SponsorBlock: $label';
    if (mode == SponsorBlockMode.off) {
      if (!_disposed && _activeSkipSegmentNotifier.value != null) {
        _activeSkipSegmentNotifier.value = null;
      }
    } else {
      final track = currentTrack;
      if (track != null && _currentSkipSegments.isEmpty) {
        unawaited(_fetchSponsorBlockSegmentsAsync(track.videoId, _playGeneration));
      } else {
        _updateSponsorBlockForPosition(_position);
      }
    }
    notifyListeners();
    try {
      await localStore.setPref(prefSponsorBlockMode, mode.name);
    } catch (_) {
      // Non-fatal persistence failure.
    }
  }

  Future<void> cycleSponsorBlockMode() {
    final next = switch (_sponsorBlockMode) {
      SponsorBlockMode.off => SponsorBlockMode.prompt,
      SponsorBlockMode.prompt => SponsorBlockMode.auto,
      SponsorBlockMode.auto => SponsorBlockMode.off,
    };
    return setSponsorBlockMode(next);
  }

  Future<void> skipActiveSegment() async {
    final seg = _activeSkipSegmentNotifier.value;
    if (seg == null) return;
    _skippedSegmentUuids.add(seg.uuid);
    _activeSkipSegmentNotifier.value = null;
    _statusMessage = '${seg.displayLabel} atlandı';
    try {
      await _player.seek(seg.end);
    } catch (_) {
      // Non-fatal seek error.
    }
  }

  void dismissActiveSegment() {
    final seg = _activeSkipSegmentNotifier.value;
    if (seg == null) return;
    _skippedSegmentUuids.add(seg.uuid);
    _activeSkipSegmentNotifier.value = null;
  }

  Future<void> refreshAudioCacheState() async {
    try {
      await audioCacheService.init();
      final total = await audioCacheService.getTotalBytes();
      final track = currentTrack;
      final cachedNow = track != null
          ? await audioCacheService.isCached(track.videoId)
          : false;
      if (_disposed) return;
      final changed =
          total != _audioCacheBytes || cachedNow != _isCurrentTrackCached;
      _audioCacheBytes = total;
      _isCurrentTrackCached = cachedNow;
      if (changed) notifyListeners();
    } catch (_) {
      // Non-fatal: cache dir may be unavailable in headless tests.
    }
  }

  Future<bool> isTrackCached(String videoId) {
    return audioCacheService.isCached(videoId).catchError((_) => false);
  }

  Future<void> setAudioCacheMaxMb(int maxMb) async {
    final cleanMb = maxMb < 0 ? 0 : maxMb;
    _audioCacheMaxMb = cleanMb;
    _statusMessage = cleanMb == 0
        ? 'Çevrimdışı önbellek kapatıldı'
        : 'Önbellek limiti: ${cleanMb >= 1024 ? "${cleanMb ~/ 1024} GB" : "$cleanMb MB"}';
    try {
      await audioCacheService.setMaxBytes(cleanMb * 1024 * 1024);
      _audioCacheBytes = await audioCacheService.getTotalBytes();
      final track = currentTrack;
      _isCurrentTrackCached = track != null
          ? await audioCacheService.isCached(track.videoId)
          : false;
    } catch (_) {
      // Non-fatal cache resize failure.
    }
    notifyListeners();
    try {
      await localStore.setPref(prefAudioCacheMaxMb, cleanMb.toString());
    } catch (_) {
      // Non-fatal persistence failure.
    }
  }

  Future<bool> cacheCurrentTrack() async {
    final track = currentTrack;
    if (track == null) return false;
    if (_audioCacheMaxMb <= 0) {
      _statusMessage = 'Çevrimdışı önbellek ayarlardan kapalı';
      notifyListeners();
      return false;
    }
    if (_isCachingTrack) return false;

    try {
      if (await audioCacheService.isCached(track.videoId)) {
        _isCurrentTrackCached = true;
        _audioCacheBytes = await audioCacheService.getTotalBytes();
        notifyListeners();
        return true;
      }
    } catch (_) {}

    _isCachingTrack = true;
    _cacheDownloadProgress = 0.0;
    notifyListeners();

    try {
      final sources = await streamService.resolveAudioSources(
        track.videoId,
        lowDataMode: _lowDataMode,
      );
      for (final source in sources) {
        if (!LocalStreamProxy.isAllowedUpstreamUrl(source.url)) continue;
        final mime = source.cleanMimeType;
        if (AudioCacheService.extensionForMimeType(mime) == null) continue;
        final entry = await audioCacheService.cacheStreamFromUrl(
          track.videoId,
          source.url,
          mimeType: mime,
          userAgent: source.effectiveUserAgent,
          urlValidator: LocalStreamProxy.isAllowedUpstreamUrl,
          onProgress: (p) {
            if (_disposed) return;
            _cacheDownloadProgress = p.clamp(0.0, 1.0);
          },
        );
        if (entry != null) {
          if (_disposed) return true;
          _audioCacheBytes = await audioCacheService.getTotalBytes();
          if (currentTrack?.videoId == track.videoId) {
            _isCurrentTrackCached = true;
          }
          _statusMessage = 'Çevrimdışı önbelleğe kaydedildi: ${track.title}';
          return true;
        }
      }
      if (!_disposed) {
        _statusMessage = 'Önbelleğe kaydetme başarısız';
      }
      return false;
    } catch (e) {
      if (!_disposed) {
        _statusMessage =
            'Önbelleğe kaydetme hatası: ${sanitizeErrorMessage(e)}';
      }
      return false;
    } finally {
      if (!_disposed) {
        _isCachingTrack = false;
        _cacheDownloadProgress = 0.0;
        notifyListeners();
      }
    }
  }

  Future<void> clearAudioCache() async {
    try {
      await audioCacheService.clear();
    } catch (_) {
      // Non-fatal clear error.
    }
    _audioCacheBytes = 0;
    _isCurrentTrackCached = false;
    _statusMessage = 'Çevrimdışı önbellek temizlendi';
    notifyListeners();
  }

  /// On-demand lyrics fetch from LRCLIB (never called automatically in background).
  Future<LyricsResult?> fetchCurrentLyrics({bool forceRefresh = false}) {
    final track = currentTrack;
    if (track == null) return Future<LyricsResult?>.value(null);
    final dur = _duration > Duration.zero
        ? _duration
        : (track.durationSeconds != null
            ? Duration(seconds: track.durationSeconds!)
            : null);
    return lyricsService.fetchLyrics(
      title: track.title,
      artist: track.artist,
      duration: dur,
      forceRefresh: forceRefresh,
    );
  }

  static RepeatMode parseRepeatMode(String? raw) {
    switch (raw?.trim().toLowerCase()) {
      case 'all':
        return RepeatMode.all;
      case 'one':
        return RepeatMode.one;
      case 'off':
      default:
        return RepeatMode.off;
    }
  }

  /// Extracts a strictly validated YouTube / YouTube Music video ID from an
  /// HTTPS URL on the allowlisted hosts only (rejects http://, userInfo,
  /// non-allowlisted hosts, control chars, and invalid IDs).
  static String? extractYoutubeVideoId(String input) {
    if (RegExp(r'[\x00-\x1f\x7f\\]').hasMatch(input)) {
      return null;
    }
    final trimmed = input.trim();
    if (trimmed.isEmpty || RegExp(r'\s').hasMatch(trimmed)) {
      return null;
    }
    final uri = Uri.tryParse(trimmed);
    if (uri == null || !uri.hasScheme) return null;
    if (uri.scheme.toLowerCase() != 'https') return null;
    if (uri.userInfo.isNotEmpty) return null;

    final host = uri.host.toLowerCase();
    if (!_allowedYoutubeHosts.contains(host)) return null;

    String? candidate;
    final segments =
        uri.pathSegments.where((s) => s.isNotEmpty).toList(growable: false);
    if (host == 'youtu.be') {
      if (segments.length != 1) return null;
      candidate = segments.first;
    } else {
      final path = uri.path.toLowerCase();
      if (path == '/watch' || path == '/watch/') {
        candidate = uri.queryParameters['v'];
      } else if (segments.length >= 2 &&
          (segments.first.toLowerCase() == 'shorts' ||
              segments.first.toLowerCase() == 'live' ||
              segments.first.toLowerCase() == 'embed')) {
        candidate = segments[1];
      }
    }

    if (candidate == null || !youtubeVideoIdRegex.hasMatch(candidate)) {
      return null;
    }
    return candidate;
  }

  /// Validates [videoId], adds a minimal placeholder [Track], and starts
  /// playback immediately. Returns `false` if [videoId] fails validation.
  Future<bool> playVideoId(String videoId) async {
    final clean = videoId.trim();
    if (!youtubeVideoIdRegex.hasMatch(clean)) return false;
    final track = Track(
      videoId: clean,
      title: 'YouTube Parçası',
      artist: 'Bağlantıdan Oynatılıyor',
    );
    await playTrack(track);
    return true;
  }

  /// Reads the non-sensitive device backup JSON, merges it into local SQLite,
  /// reloads library collections into memory, and returns the count of newly
  /// restored items (favorites + followed/blocked artists + playlists + tracks).
  Future<int> restoreLibraryFromDevice() async {
    final rawJson = await DeviceBackupService.readLibraryBackup();
    if (rawJson == null || rawJson.trim().isEmpty) {
      return 0;
    }
    return _importBackupJsonAndCount(rawJson);
  }

  /// Opens the Android SAF file picker to restore a non-sensitive library
  /// backup JSON file (works across uninstall/reinstall on Android 10+).
  Future<int> restoreLibraryViaFilePicker() async {
    final rawJson = await DeviceBackupService.pickAndReadLibraryBackup();
    if (rawJson == null || rawJson.trim().isEmpty) {
      return 0;
    }
    return _importBackupJsonAndCount(rawJson);
  }

  Future<int> _importBackupJsonAndCount(String rawJson) async {
    int totalItems() =>
        _favorites.length +
        _followedArtists.length +
        _blockedArtists.length +
        _playlists.length +
        _playlists.fold<int>(0, (sum, p) => sum + p.trackCount);

    final beforeCount = totalItems();
    await localStore.importSyncJson(rawJson);
    await refreshLibrary();
    _hasPendingBackupRestore = false;
    notifyListeners();
    final delta = totalItems() - beforeCount;
    return delta > 0 ? delta : 0;
  }

  Future<void> _refreshGoogleSyncStatusSilently() async {
    try {
      final status = await googleSyncService.getStatus();
      if (_disposed) return;
      _googleSyncStatus = status;
      notifyListeners();
    } catch (_) {
      // Non-fatal: secure vault may be unavailable in tests/headless mode.
    }
  }

  Future<void> checkForUpdatesSilently() async {
    try {
      final repo = (await localStore.getPref('github_update_repo'))?.trim();
      if (repo == null || repo.isEmpty) return;
      final info = await updateService.checkSilently(repo);
      if (_disposed) return;
      if (info != null && info.hasUpdate) {
        _availableUpdate = info;
        notifyListeners();
      }
    } catch (_) {
      // Silent startup update check must never surface errors.
    }
  }

  Future<GoogleSyncStatus> getGoogleSyncStatus() async {
    final status = await googleSyncService.getStatus();
    if (!_disposed) {
      _googleSyncStatus = status;
      notifyListeners();
    }
    return status;
  }

  Future<GoogleSyncStatus> connectGoogleSync({
    required String clientId,
    String? clientSecret,
    String? passphrase,
  }) async {
    final status = await googleSyncService.connectWithGoogle(
      clientId: clientId,
      clientSecret: clientSecret,
      passphrase: passphrase,
    );
    if (!_disposed) {
      _googleSyncStatus = status;
      notifyListeners();
    }
    return status;
  }

  Future<String> syncWithGoogle() async {
    final localPayload = await localStore.exportSyncSnapshot();
    final result = await googleSyncService.syncPayload(
      localPayload,
      mergeFn: _mergeSyncPayloads,
    );
    await localStore.mergeSyncSnapshot(result.mergedPayload);
    await refreshLibrary();
    _scheduleDeviceBackup();
    try {
      _googleSyncStatus = await googleSyncService.getStatus();
    } catch (_) {}
    notifyListeners();
    return result.summary.isNotEmpty
        ? result.summary
        : 'Google hesabı ile eşitleme tamamlandı';
  }

  Future<void> disconnectGoogleSync() async {
    await googleSyncService.disconnectAndRevoke();
    try {
      _googleSyncStatus = await googleSyncService.getStatus();
    } catch (_) {
      _googleSyncStatus = const GoogleSyncStatus(isConnected: false);
    }
    notifyListeners();
  }

  static Map<String, dynamic> _mergeSyncPayloads(
    Map<String, dynamic> local,
    Map<String, dynamic> remote,
  ) {
    final favMap = <String, Map<String, dynamic>>{};
    for (final src in [remote, local]) {
      final favs = (src['favorites'] as List?) ?? const [];
      for (final raw in favs) {
        if (raw is! Map) continue;
        final m = Map<String, dynamic>.from(raw);
        final vid = m['videoId'] as String?;
        if (vid != null && vid.isNotEmpty) {
          favMap[vid] = m;
        }
      }
    }

    final artistMap = <String, Map<String, dynamic>>{};
    for (final src in [remote, local]) {
      final artists = (src['followedArtists'] as List?) ?? const [];
      for (final raw in artists) {
        if (raw is! Map) continue;
        final m = Map<String, dynamic>.from(raw);
        final aid = m['artistId'] as String?;
        if (aid != null && aid.isNotEmpty) {
          artistMap[aid] = m;
        }
      }
    }

    final playlistNames = <String, String>{};
    final playlistTracks = <String, Map<String, Map<String, dynamic>>>{};
    for (final src in [remote, local]) {
      final playlists = (src['playlists'] as List?) ?? const [];
      for (final raw in playlists) {
        if (raw is! Map) continue;
        final name = (raw['name'] as String?)?.trim();
        if (name == null || name.isEmpty) continue;
        final key = name.toLowerCase();
        playlistNames.putIfAbsent(key, () => name);
        final trackMap =
            playlistTracks.putIfAbsent(key, () => <String, Map<String, dynamic>>{});
        final tracks = (raw['tracks'] as List?) ?? const [];
        for (final tRaw in tracks) {
          if (tRaw is! Map) continue;
          final tm = Map<String, dynamic>.from(tRaw);
          final vid = tm['videoId'] as String?;
          if (vid != null && vid.isNotEmpty) {
            trackMap[vid] = tm;
          }
        }
      }
    }

    final blockedMap = <String, Map<String, dynamic>>{};
    for (final src in [remote, local]) {
      final blocked = (src['blockedArtists'] as List?) ?? const [];
      for (final raw in blocked) {
        if (raw is! Map) continue;
        final m = Map<String, dynamic>.from(raw);
        final name = (m['name'] as String?)?.trim();
        if (name == null || name.isEmpty) continue;
        final aid = (m['artistId'] as String?)?.trim();
        final key = (m['artistKey'] as String?)?.trim();
        final finalKey = (key != null && key.isNotEmpty)
            ? key
            : BlockedArtist.buildKey(artistId: aid, name: name);
        blockedMap[finalKey] = <String, dynamic>{
          'artistKey': finalKey,
          if (aid != null && aid.isNotEmpty) 'artistId': aid,
          'name': name,
        };
      }
    }

    return <String, dynamic>{
      'favorites': favMap.values.toList(),
      'followedArtists': artistMap.values.toList(),
      'blockedArtists': blockedMap.values.toList(),
      'playlists': playlistNames.entries
          .map(
            (e) => <String, dynamic>{
              'name': e.value,
              'tracks': playlistTracks[e.key]?.values.toList() ?? const [],
            },
          )
          .toList(),
    };
  }

  Future<void> refreshLibrary() async {
    _favorites = await localStore.getFavorites();
    _history = await localStore.getRecentHistory();
    _playlists = await localStore.getPlaylists();
    _followedArtists = await localStore.getFollowedArtists();
    _blockedArtists = await localStore.getBlockedArtists();
    notifyListeners();
  }

  bool isArtistBlocked({String? artistId, required String artistName}) {
    for (final b in _blockedArtists) {
      if (b.matches(trackArtistId: artistId, trackArtistName: artistName)) {
        return true;
      }
    }
    return false;
  }

  bool isTrackBlocked(Track track) =>
      isArtistBlocked(artistId: track.artistId, artistName: track.artist);

  Future<BlockedArtist> blockArtist({
    String? artistId,
    required String artistName,
  }) async {
    final blocked = await localStore.blockArtist(
      artistId: artistId,
      name: artistName,
    );
    _blockedArtists = await localStore.getBlockedArtists();
    _followedArtists = await localStore.getFollowedArtists();

    // Remove queued songs from the newly blocked artist; skip if currently playing.
    final playing = currentTrack;
    final playingWasBlocked = playing != null &&
        blocked.matches(
          trackArtistId: playing.artistId,
          trackArtistName: playing.artist,
        );
    final oldIdx = _currentIndex;
    final removedBeforeCurrent = <int>[];
    for (var i = 0; i < _queue.length; i++) {
      final t = _queue[i];
      if (blocked.matches(trackArtistId: t.artistId, trackArtistName: t.artist)) {
        if (i < oldIdx) removedBeforeCurrent.add(i);
      }
    }
    _queue.removeWhere(
      (t) => blocked.matches(
        trackArtistId: t.artistId,
        trackArtistName: t.artist,
      ),
    );
    if (_queue.isEmpty) {
      _currentIndex = -1;
      _prefetchGeneration++;
      _prefetchedVideoId = null;
      _prefetchedLowDataMode = null;
      if (playingWasBlocked) {
        unawaited(_player.stop());
      }
    } else if (playingWasBlocked) {
      _currentIndex = (oldIdx - removedBeforeCurrent.length)
          .clamp(0, _queue.length - 1);
      unawaited(_playCurrentIndex());
    } else if (oldIdx >= 0) {
      _currentIndex = (oldIdx - removedBeforeCurrent.length)
          .clamp(0, _queue.length - 1);
      _invalidateAndPrefetchNext();
    }

    notifyListeners();
    _scheduleDeviceBackup();
    return blocked;
  }

  Future<void> unblockArtist(BlockedArtist artist) async {
    await localStore.unblockArtist(
      artistKey: artist.artistKey,
      artistId: artist.artistId,
      name: artist.name,
    );
    await refreshLibrary();
    _scheduleDeviceBackup();
  }

  bool isFollowingArtist(String? artistId, String artistName) {
    if (artistId != null &&
        _followedArtists.any((a) => a.artistId == artistId)) {
      return true;
    }
    final normalized = artistName.trim().toLowerCase();
    return _followedArtists.any((a) => a.name.trim().toLowerCase() == normalized);
  }

  Future<bool> toggleFollowArtist({
    String? artistId,
    required String artistName,
  }) async {
    final existing = _followedArtists.where((a) =>
        (artistId != null && a.artistId == artistId) ||
        a.name.trim().toLowerCase() == artistName.trim().toLowerCase());
    if (existing.isNotEmpty) {
      await localStore.unfollowArtist(existing.first.artistId);
      await refreshLibrary();
      _scheduleDeviceBackup();
      return false;
    }

    String? resolvedId = artistId;
    String resolvedName = artistName;
    if (resolvedId == null || resolvedId.isEmpty) {
      final found = await ytmClient.resolveArtistByName(artistName);
      if (found == null) return false;
      resolvedId = found.artistId;
      resolvedName = found.name;
    }
    await localStore.followArtist(resolvedId, resolvedName);
    await refreshLibrary();
    _scheduleDeviceBackup();
    return true;
  }

  Future<void> followArtist(FollowedArtist artist) async {
    await localStore.followArtist(artist.artistId, artist.name);
    await refreshLibrary();
    _scheduleDeviceBackup();
  }

  Future<void> unfollowArtist(String artistId) async {
    await localStore.unfollowArtist(artistId);
    _followedLatestTracks.removeWhere((t) => t.artistId == artistId);
    await refreshLibrary();
    _scheduleDeviceBackup();
  }

  Future<void> searchArtists(String query) async {
    final q = query.trim();
    if (q.isEmpty) {
      _artistSearchResults = [];
      notifyListeners();
      return;
    }
    _isLoadingArtists = true;
    notifyListeners();
    try {
      _artistSearchResults = await ytmClient.searchArtists(q);
    } finally {
      _isLoadingArtists = false;
      notifyListeners();
    }
  }

  Future<void> loadFollowedLatestTracks() async {
    if (_followedArtists.isEmpty) {
      _followedLatestTracks = [];
      notifyListeners();
      return;
    }
    _isLoadingArtists = true;
    notifyListeners();

    try {
      final combined = <Track>[];
      final seen = <String>{};
      for (final artist in _followedArtists.take(10)) {
        final tracks = await ytmClient.getArtistLatestTracks(
          artist.artistId,
          artistName: artist.name,
          maxTracks: 5,
        );
        for (final t in tracks) {
          if (seen.add(t.videoId)) combined.add(t);
        }
      }
      _followedLatestTracks = combined;
    } finally {
      _isLoadingArtists = false;
      notifyListeners();
    }
  }

  Future<List<Track>> getArtistTracks(FollowedArtist artist) {
    return ytmClient.getArtistLatestTracks(
      artist.artistId,
      artistName: artist.name,
      maxTracks: 15,
    );
  }

  Future<ArtistProfile> getArtistProfile(FollowedArtist artist) {
    return ytmClient.getArtistProfile(
      artist.artistId,
      artistName: artist.name,
    );
  }

  /// Strips signed URLs, bearer/GitHub tokens, and local filesystem paths
  /// before surfacing exception text in the UI.
  static String sanitizeErrorMessage(
    Object error, {
    String fallback = 'İşlem başarısız oldu',
  }) {
    if (error is SocketException) {
      return 'Ağ bağlantısı kurulamadı';
    }
    if (error is TimeoutException) {
      return 'İstek zaman aşımına uğradı';
    }
    if (error is HandshakeException) {
      return 'Güvenli TLS bağlantısı kurulamadı';
    }
    if (error is FormatException) {
      return 'Geçersiz veri biçimi';
    }
    if (error is HttpException) {
      return 'Sunucu bağlantısında hata oluştu';
    }

    String raw;
    if (error is StateError) {
      raw = error.message;
    } else if (error is ArgumentError) {
      raw = error.message?.toString() ?? fallback;
    } else {
      return fallback;
    }

    var cleaned = raw
        .replaceAll(_bearerRedactionRegex, 'Bearer [redacted]')
        .replaceAll(_ghTokenRedactionRegex, '[redacted]')
        .replaceAll(_urlRedactionRegex, '[url]')
        .replaceAll(_winPathRedactionRegex, '[path]')
        .replaceAll(_unixPathRedactionRegex, '[path]')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (cleaned.isEmpty) return fallback;
    if (cleaned.length > 160) {
      cleaned = '${cleaned.substring(0, 157)}...';
    }
    return cleaned;
  }

  static Future<String> _readUtf8Limited(
    HttpClientResponse resp,
    int maxBytes,
  ) async {
    if (resp.contentLength > maxBytes) {
      throw StateError('Yanıt boyutu izin verilen sınırı aşıyor.');
    }
    final builder = BytesBuilder(copy: false);
    var total = 0;
    await for (final chunk in resp) {
      total += chunk.length;
      if (total > maxBytes) {
        throw StateError('Yanıt boyutu izin verilen sınırı aşıyor.');
      }
      builder.add(chunk);
    }
    return utf8.decode(builder.takeBytes(), allowMalformed: true);
  }

  Future<String?> _readGithubToken() async {
    await _migrateLegacyGithubToken();
    try {
      final tok = (await _secureVault.read(GoogleSyncService.githubTokenKey))
          ?.trim();
      return (tok != null && tok.isNotEmpty) ? tok : null;
    } catch (_) {
      return null;
    }
  }

  Future<void> _migrateLegacyGithubToken() async {
    try {
      final legacy = (await localStore.getPref('github_token'))?.trim();
      if (legacy == null || legacy.isEmpty) return;
      final existing =
          (await _secureVault.read(GoogleSyncService.githubTokenKey))?.trim();
      if (existing == null || existing.isEmpty) {
        await _secureVault.write(GoogleSyncService.githubTokenKey, legacy);
      }
      await localStore.deletePref('github_token');
    } catch (_) {
      // Best-effort migration; do not block startup if vault channel unavailable.
    }
  }

  /// Returns `true` when a GitHub token is saved in the secure vault
  /// (after migrating any legacy plaintext SQLite entry).
  Future<bool> hasSavedGithubToken() async {
    final tok = await _readGithubToken();
    return tok != null && tok.isNotEmpty;
  }

  Future<String> syncWithPc(String address, String pin) async {
    final trimmed = address.trim();
    if (trimmed.isEmpty) {
      throw ArgumentError('PC adresi boş olamaz');
    }
    final cleanPin = pin.trim();
    if (!_lanPinRegex.hasMatch(cleanPin)) {
      throw ArgumentError('PIN 4-8 haneli rakam olmalıdır');
    }

    final normalized = (trimmed.startsWith('http://') ||
                trimmed.startsWith('https://')
            ? trimmed
            : 'http://$trimmed')
        .replaceAll(RegExp(r'/+$'), '');
    final uri = Uri.tryParse('$normalized/sync');
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
      throw ArgumentError('Geçersiz PC adresi');
    }
    if (uri.userInfo.isNotEmpty) {
      throw ArgumentError('PC adresinde kullanıcı bilgisi kullanılamaz');
    }
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') {
      throw ArgumentError('Yalnızca http:// veya https:// desteklenir');
    }
    if (scheme == 'http' && !UpdateService.isLocalLanHost(uri.host)) {
      throw ArgumentError(
        'Şifresiz HTTP eşitleme yalnızca yerel ağ (LAN) adresleri için izin verilir.',
      );
    }

    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 8);
    try {
      final snapshot = await localStore.exportSyncSnapshot();
      final req = await client.postUrl(uri);
      req.followRedirects = false;
      req.headers.set('Content-Type', 'application/json; charset=utf-8');
      req.headers.set('X-Sync-Pin', cleanPin);
      req.add(utf8.encode(jsonEncode(snapshot)));

      final resp = await req.close().timeout(const Duration(seconds: 12));
      final body = await _readUtf8Limited(resp, LocalStore.maxSyncJsonBytes);
      if (resp.statusCode == 403) {
        throw StateError('PIN hatalı');
      }
      if (resp.statusCode >= 300 && resp.statusCode < 400) {
        throw StateError('Beklenmeyen yönlendirme reddedildi');
      }
      if (resp.statusCode != 200) {
        throw StateError('Sunucu hatası (${resp.statusCode})');
      }
      final merged = jsonDecode(body);
      if (merged is Map) {
        await localStore.mergeSyncSnapshot(Map<String, dynamic>.from(merged));
        await refreshLibrary();
        _scheduleDeviceBackup();
      }
      return 'Senkronizasyon tamamlandı';
    } finally {
      client.close(force: true);
    }
  }

  Future<String?> getSavedPref(String key) => localStore.getPref(key);
  Future<void> savePref(String key, String value) =>
      localStore.setPref(key, value);

  Future<String> exportSyncJson() async {
    final snap = await localStore.exportSyncSnapshot();
    return jsonEncode(snap);
  }

  Future<void> importSyncJson(String rawJson) async {
    await localStore.importSyncJson(rawJson);
    await refreshLibrary();
    _scheduleDeviceBackup();
  }

  /// Cross-network bidirectional sync via a private GitHub Gist (`ytm_terminal_sync.json`).
  /// Persists [token] in the secure vault ONLY after a 2xx GitHub API response.
  Future<String> syncWithGithubGist(String token) async {
    var tok = token.trim();
    if (tok.isEmpty) {
      tok = await _readGithubToken() ?? '';
    }
    if (tok.isEmpty) {
      throw ArgumentError('GitHub Token boş olamaz');
    }
    if (_tokenWhitespaceRegex.hasMatch(tok)) {
      throw ArgumentError('Geçersiz GitHub Token formatı');
    }

    String? gistId = (await localStore.getPref('github_gist_id'))?.trim();
    if (gistId != null && gistId.isNotEmpty && !_gistIdRegex.hasMatch(gistId)) {
      await localStore.deletePref('github_gist_id');
      gistId = null;
    }

    const syncFileName = 'ytm_terminal_sync.json';
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 10);
    var tokenVerified = false;

    Future<void> persistVerifiedToken() async {
      if (tokenVerified) return;
      tokenVerified = true;
      await _secureVault.write(GoogleSyncService.githubTokenKey, tok);
      await localStore.deletePref('github_token');
    }

    Future<Map<String, dynamic>> ghReq(
      String method,
      String path, {
      Map<String, dynamic>? body,
    }) async {
      final req =
          await client.openUrl(method, Uri.parse('https://api.github.com$path'));
      req.followRedirects = false;
      req.headers.set('Accept', 'application/vnd.github+json');
      req.headers.set('Authorization', 'Bearer $tok');
      req.headers.set('User-Agent', 'YTM-Terminal-App');
      if (body != null) {
        req.headers.set('Content-Type', 'application/json; charset=utf-8');
        req.add(utf8.encode(jsonEncode(body)));
      }
      final resp = await req.close().timeout(const Duration(seconds: 15));
      final text = await _readUtf8Limited(resp, LocalStore.maxSyncJsonBytes);
      if (resp.statusCode == 401 || resp.statusCode == 403) {
        throw const _GithubHttpException(
          401,
          'GitHub Token geçersiz veya "gist" yetkisi eksik',
        );
      }
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        throw _GithubHttpException(
          resp.statusCode,
          'GitHub hatası (${resp.statusCode})',
        );
      }
      await persistVerifiedToken();
      final parsed = jsonDecode(text);
      return parsed is Map<String, dynamic> ? parsed : <String, dynamic>{};
    }

    try {
      // 1. Find existing gist if gistId is not cached yet.
      if (gistId == null || gistId.isEmpty) {
        final req = await client.openUrl(
          'GET',
          Uri.parse('https://api.github.com/gists?per_page=30'),
        );
        req.followRedirects = false;
        req.headers.set('Accept', 'application/vnd.github+json');
        req.headers.set('Authorization', 'Bearer $tok');
        req.headers.set('User-Agent', 'YTM-Terminal-App');
        final resp = await req.close().timeout(const Duration(seconds: 15));
        final text = await _readUtf8Limited(resp, LocalStore.maxSyncJsonBytes);
        if (resp.statusCode == 401 || resp.statusCode == 403) {
          throw StateError('GitHub Token geçersiz veya "gist" yetkisi eksik');
        }
        if (resp.statusCode == 200) {
          await persistVerifiedToken();
          final list = jsonDecode(text);
          if (list is List) {
            for (final g in list) {
              if (g is Map &&
                  g['files'] is Map &&
                  (g['files'] as Map).containsKey(syncFileName)) {
                final candidateId = (g['id'] is String)
                    ? (g['id'] as String).trim()
                    : null;
                if (candidateId != null && _gistIdRegex.hasMatch(candidateId)) {
                  gistId = candidateId;
                  break;
                }
              }
            }
          }
        }
      }

      // 2. Pull and merge remote snapshot if gist exists.
      if (gistId != null && gistId.isNotEmpty) {
        try {
          final gistData = await ghReq('GET', '/gists/$gistId');
          final files = gistData['files'];
          if (files is Map && files[syncFileName] is Map) {
            final content = files[syncFileName]['content'];
            if (content is String && content.trim().isNotEmpty) {
              if (content.length > LocalStore.maxSyncJsonBytes ||
                  utf8.encode(content).length > LocalStore.maxSyncJsonBytes) {
                throw StateError('Gist içeriği izin verilen boyut sınırını aşıyor');
              }
              final remote = jsonDecode(content);
              if (remote is Map) {
                await localStore.mergeSyncSnapshot(
                  Map<String, dynamic>.from(remote),
                );
                await refreshLibrary();
                _scheduleDeviceBackup();
              }
            }
          }
        } on _GithubHttpException catch (e) {
          if (e.statusCode == 404) {
            gistId = null;
            await localStore.deletePref('github_gist_id');
          } else {
            throw StateError(e.message);
          }
        }
      }

      // 3. Push merged snapshot back to private Gist.
      final merged = await localStore.exportSyncSnapshot();
      final payload = {
        'description': 'YTM Terminal Sync (Private)',
        'public': false,
        'files': {
          syncFileName: {
            'content': const JsonEncoder.withIndent('  ').convert(merged),
          },
        },
      };

      if (gistId != null && gistId.isNotEmpty) {
        try {
          await ghReq('PATCH', '/gists/$gistId', body: payload);
        } on _GithubHttpException catch (e) {
          throw StateError(e.message);
        }
      } else {
        try {
          final created = await ghReq('POST', '/gists', body: payload);
          final createdId = created['id'] is String
              ? (created['id'] as String).trim()
              : null;
          gistId = (createdId != null && _gistIdRegex.hasMatch(createdId))
              ? createdId
              : null;
        } on _GithubHttpException catch (e) {
          throw StateError(e.message);
        }
      }
      if (gistId != null && gistId.isNotEmpty) {
        await localStore.setPref('github_gist_id', gistId);
      }
      return 'Bulut senkronizasyonu tamamlandı';
    } on _GithubHttpException catch (e) {
      throw StateError(e.message);
    } finally {
      client.close(force: true);
    }
  }

  Future<int> createPlaylist(String name) async {
    final id = await localStore.createPlaylist(name);
    await refreshLibrary();
    _scheduleDeviceBackup();
    return id;
  }

  Future<void> deletePlaylist(int playlistId) async {
    await localStore.deletePlaylist(playlistId);
    await refreshLibrary();
    _scheduleDeviceBackup();
  }

  Future<List<Track>> getPlaylistTracks(int playlistId) =>
      localStore.getPlaylistTracks(playlistId);

  Future<void> addTrackToPlaylist(int playlistId, Track track) async {
    await localStore.addTrackToPlaylist(playlistId, track);
    await refreshLibrary();
    _scheduleDeviceBackup();
  }

  Future<void> removeTrackFromPlaylist(int playlistId, String videoId) async {
    await localStore.removeTrackFromPlaylist(playlistId, videoId);
    await refreshLibrary();
    _scheduleDeviceBackup();
  }

  bool isFavorite(String videoId) =>
      _favorites.any((t) => t.videoId == videoId);

  Future<void> toggleFavorite(Track track) async {
    await localStore.toggleFavorite(track);
    await refreshLibrary();
    _scheduleDeviceBackup();
  }

  Future<void> loadDiscoverFeed({
    String? genre,
    bool forceRefresh = false,
  }) async {
    final targetGenre = (genre ?? _activeDiscoverGenre).trim().isEmpty
        ? 'Tümü'
        : (genre ?? _activeDiscoverGenre).trim();
    if (!forceRefresh &&
        targetGenre == _activeDiscoverGenre &&
        (_discoverTrending.isNotEmpty || _discoverNewReleases.isNotEmpty)) {
      return;
    }

    _activeDiscoverGenre = targetGenre;
    _isLoadingDiscover = true;
    notifyListeners();

    try {
      final feed = await ytmClient.getDiscoverFeed(genre: targetGenre);
      if (_disposed || _activeDiscoverGenre != targetGenre) return;
      _discoverTrending = feed.trendingTracks;
      _discoverNewReleases = feed.newTracks;
      _discoverArtists = feed.artists;
      if (_recommendations.isEmpty && feed.trendingTracks.isNotEmpty) {
        _recommendations = feed.trendingTracks;
      }
    } catch (_) {
      // Non-fatal: keep previous discovery content if network temporarily drops.
    } finally {
      if (!_disposed && _activeDiscoverGenre == targetGenre) {
        _isLoadingDiscover = false;
        notifyListeners();
      }
    }
  }

  Future<void> loadRecommendations() async {
    _isLoadingList = true;
    _statusMessage = 'loading recommendations...';
    notifyListeners();

    try {
      final combined = <Track>[];
      final seen = <String>{};

      // First prioritize tracks similar to the user's most recently played song.
      if (_history.isNotEmpty) {
        final similar =
            await ytmClient.getSimilarTracks(_history.first.videoId);
        for (final t in similar) {
          if (seen.add(t.videoId)) combined.add(t);
        }
      }

      if (combined.length < 15) {
        final home = await ytmClient.getHomeRecommendations();
        for (final t in home) {
          if (seen.add(t.videoId)) combined.add(t);
        }
      }

      _recommendations = combined;
      _statusMessage =
          combined.isEmpty ? 'ready — search to play' : 'recommendations ready';
    } catch (e) {
      _statusMessage =
          'offline or api error: ${sanitizeErrorMessage(e, fallback: 'Bağlantı hatası')}';
    } finally {
      _isLoadingList = false;
      notifyListeners();
    }
  }

  Future<void> search(String query) async {
    final q = query.trim();
    if (q.isEmpty) return;

    _isLoadingList = true;
    _statusMessage = 'searching "$q"...';
    notifyListeners();

    try {
      final resultsFuture = ytmClient.search(q);
      final artistsFuture = ytmClient.searchArtists(q);
      _searchResults = await resultsFuture;
      _searchArtists = (await artistsFuture).take(5).toList();
      _statusMessage = '${_searchResults.length} results for "$q"';
    } catch (e) {
      _statusMessage =
          'search failed: ${sanitizeErrorMessage(e, fallback: 'Arama başarısız')}';
    } finally {
      _isLoadingList = false;
      notifyListeners();
    }
  }

  Future<void> playTrack(Track track, {List<Track>? fromList}) async {
    if (fromList != null && fromList.isNotEmpty) {
      _queue = List<Track>.from(fromList);
      _currentIndex = _queue.indexWhere((t) => t.videoId == track.videoId);
      if (_currentIndex < 0) {
        _queue.insert(0, track);
        _currentIndex = 0;
      }
    } else {
      final existingIdx = _queue.indexWhere((t) => t.videoId == track.videoId);
      if (existingIdx >= 0) {
        _currentIndex = existingIdx;
      } else {
        _queue.add(track);
        _currentIndex = _queue.length - 1;
      }
    }

    await _playCurrentIndex();

    if (_autoRadio && _queue.length - _currentIndex <= 2) {
      unawaited(_appendSimilarTracks(track.videoId));
    }
  }

  /// Returns a new shuffled copy of [tracks] using Fisher-Yates with
  /// [random] (defaults to [Random.secure]), filtering empty `videoId`s,
  /// deduplicating by `videoId`, and excluding tracks matching [isBlocked].
  static List<Track> shuffleTrackList(
    List<Track> tracks, {
    bool Function(Track)? isBlocked,
    Random? random,
  }) {
    final seen = <String>{};
    final playable = <Track>[];
    for (final track in tracks) {
      final vid = track.videoId.trim();
      if (vid.isEmpty) continue;
      if (!seen.add(vid)) continue;
      if (isBlocked != null && isBlocked(track)) continue;
      playable.add(track);
    }
    if (playable.length <= 1) return playable;

    final rng = random ?? Random.secure();
    for (var i = playable.length - 1; i > 0; i--) {
      final j = rng.nextInt(i + 1);
      final tmp = playable[i];
      playable[i] = playable[j];
      playable[j] = tmp;
    }
    return playable;
  }

  /// Whether [shuffleQueue] can meaningfully reorder tracks right now.
  /// True when idle with >= 2 tracks, or when active with >= 2 upcoming tracks.
  bool get canShuffleQueue {
    if (_queue.length < 2) return false;
    if (_currentIndex >= 0 && _currentIndex < _queue.length) {
      return (_queue.length - _currentIndex - 1) >= 2;
    }
    return true;
  }

  /// Deduplicates [tracks] by `videoId`, filters out blocked artists via
  /// [isTrackBlocked], shuffles with `Random.secure()` Fisher-Yates, replaces
  /// the queue, and starts playing track 0 immediately. Returns count queued.
  Future<int> playShuffled(
    List<Track> tracks, {
    String? label,
  }) async {
    final playable = shuffleTrackList(tracks, isBlocked: isTrackBlocked);
    if (playable.isEmpty) return 0;

    _prefetchGeneration++;
    _prefetchedVideoId = null;
    _prefetchedLowDataMode = null;
    _queue = playable;
    _currentIndex = 0;
    final cleanLabel = label?.trim();
    if (cleanLabel != null && cleanLabel.isNotEmpty) {
      _statusMessage =
          '$cleanLabel — ${playable.length} şarkı karıştırılarak çalınıyor';
    } else {
      _statusMessage = '${playable.length} şarkı karıştırılarak çalınıyor';
    }
    notifyListeners();
    await _playCurrentIndex();
    return playable.length;
  }

  /// Backwards-compatible wrapper delegating to [playShuffled].
  Future<int> playArtistShuffled(
    List<Track> tracks, {
    String? artistName,
  }) =>
      playShuffled(tracks, label: artistName);

  /// Shuffles upcoming tracks in the queue after [currentIndex] without
  /// interrupting the active track (or shuffles the whole queue when idle).
  /// Refreshes next-track prefetch if the next track changed. Returns the
  /// count of shuffled tracks (0 if fewer than 2 eligible tracks exist).
  int shuffleQueue() => _shuffleQueueInternal();

  @visibleForTesting
  int debugShuffleQueueWithRandom(Random random) =>
      _shuffleQueueInternal(random: random);

  int _shuffleQueueInternal({Random? random}) {
    if (_queue.length < 2) return 0;

    final hasActiveTrack = _currentIndex >= 0 && _currentIndex < _queue.length;
    if (!hasActiveTrack) {
      final shuffled = shuffleTrackList(
        _queue,
        isBlocked: isTrackBlocked,
        random: random,
      );
      if (shuffled.length < 2 && shuffled.length == _queue.length) return 0;
      _queue = shuffled;
      _currentIndex = -1;
      _prefetchGeneration++;
      _prefetchedVideoId = null;
      _prefetchedLowDataMode = null;
      if (shuffled.length >= 2) {
        _statusMessage = '${shuffled.length} şarkı karıştırıldı';
      }
      notifyListeners();
      return shuffled.length;
    }

    final upcomingStart = _currentIndex + 1;
    if (_queue.length - upcomingStart < 2) return 0;

    final prefix = _queue.sublist(0, upcomingStart);
    final upcoming = _queue.sublist(upcomingStart);
    final seenInPrefix = <String>{
      for (final t in prefix)
        if (t.videoId.trim().isNotEmpty) t.videoId.trim(),
    };
    final shuffledUpcoming = shuffleTrackList(
      upcoming,
      isBlocked: (t) =>
          isTrackBlocked(t) || seenInPrefix.contains(t.videoId.trim()),
      random: random,
    );
    _queue = <Track>[...prefix, ...shuffledUpcoming];
    if (shuffledUpcoming.isNotEmpty) {
      _statusMessage = 'Sıradaki ${shuffledUpcoming.length} şarkı karıştırıldı';
    }
    _invalidateAndPrefetchNext();
    notifyListeners();
    return shuffledUpcoming.length;
  }

  Future<void> retryCurrentTrack() async {
    if (currentTrack == null) return;
    await _playCurrentIndex();
  }

  Future<void> _playCurrentIndex() async {
    final track = currentTrack;
    if (track == null) return;

    final gen = ++_playGeneration;
    _isLoadingSource = true;
    _isBuffering = true;
    _position = Duration.zero;
    _lastNotifiedPosition = Duration.zero;
    _lastNotifiedPositionSec = -1;
    if (!_disposed) {
      _positionNotifier.value = Duration.zero;
    }
    _currentAudioQualityLabel = null;
    _currentLoudnessDb = null;
    _isCurrentTrackCached = false;
    _resetSponsorBlockForTrack();
    _duration = track.durationSeconds != null
        ? Duration(seconds: track.durationSeconds!)
        : Duration.zero;
    _statusMessage = 'resolving stream: ${track.title}';
    notifyListeners();

    // Fetch SponsorBlock skip segments in background without delaying playback.
    unawaited(_fetchSponsorBlockSegmentsAsync(track.videoId, gen));

    try {
      _audioHandler?.setTrack(track);
      Object? lastErr;
      var loaded = false;

      // Prefer verified offline cached audio file (zero network / radio battery).
      try {
        final cached = await audioCacheService.getCached(track.videoId);
        if (gen != _playGeneration || _disposed) return;
        if (cached != null) {
          try {
            _currentLoudnessDb = streamService.getCachedLoudnessDb(track.videoId);
            await _applyCurrentVolume();
            await _player.setAudioSource(AudioSource.file(cached.file.path));
            _isCurrentTrackCached = true;
            _currentAudioQualityLabel = 'ÇEVRİMDIŞI';
            loaded = true;
          } catch (err) {
            lastErr = err;
            _isCurrentTrackCached = false;
            unawaited(audioCacheService.remove(track.videoId));
          }
        }
      } catch (_) {
        // Ignore cache lookup failure and fall back to normal streaming.
      }

      if (!loaded) {
        try {
          final proxyUri = await streamService.getProxyStreamUri(
            track.videoId,
            lowDataMode: _lowDataMode,
          );
          if (gen != _playGeneration || _disposed) return;
          _currentAudioQualityLabel = streamService.getCachedQualityLabel(
            track.videoId,
            lowDataMode: _lowDataMode,
          );
          _currentLoudnessDb = streamService.getCachedLoudnessDb(track.videoId);
          await _applyCurrentVolume();
          await _player.setAudioSource(AudioSource.uri(proxyUri));
          loaded = true;
        } catch (err) {
          lastErr = err;
        }
      }

      if (!loaded) {
        try {
          await _loadDirectFallback(track, gen, forceRefresh: true);
          loaded = true;
        } catch (err) {
          lastErr = err;
        }
      }
      if (!loaded) {
        throw lastErr ?? StateError('Ses kaynağı yüklenemedi');
      }
      if (gen != _playGeneration || _disposed) return;

      unawaited(_player.play());
      _statusMessage = 'playing: ${track.title}';
      unawaited(_recordHistoryAsync(track, gen));
      _prefetchNextTrack();
    } catch (e) {
      if (gen != _playGeneration || _disposed) return;
      _statusMessage =
          'playback error: ${sanitizeErrorMessage(e, fallback: 'Ses kaynağı yüklenemedi')}';
      _isBuffering = false;
    } finally {
      if (gen == _playGeneration) {
        _isLoadingSource = false;
      }
    }
    if (gen == _playGeneration && !_disposed) {
      notifyListeners();
    }
  }

  Future<void> _recordHistoryAsync(Track track, int gen) async {
    try {
      await localStore.recordHistory(track);
      if (gen != _playGeneration || _disposed) return;
      _history = await localStore.getRecentHistory();
      notifyListeners();
    } catch (_) {
      // Non-fatal: history persistence must not interrupt playback.
    }
  }

  void _invalidateAndPrefetchNext() {
    final nextIdx = _currentIndex + 1;
    final nextVideoId =
        (nextIdx >= 0 && nextIdx < _queue.length) ? _queue[nextIdx].videoId : null;
    if (nextVideoId != _prefetchedVideoId ||
        _prefetchedLowDataMode != _lowDataMode) {
      _prefetchGeneration++;
      _prefetchedVideoId = null;
      _prefetchedLowDataMode = null;
    }
    _prefetchNextTrack();
  }

  void _prefetchNextTrack() {
    if (_disposed) return;
    final nextIdx = _currentIndex + 1;
    if (nextIdx < 0 || nextIdx >= _queue.length) return;
    final nextTrack = _queue[nextIdx];
    if (nextTrack.videoId == currentTrack?.videoId) return;
    if (_prefetchedVideoId == nextTrack.videoId &&
        _prefetchedLowDataMode == _lowDataMode) {
      return;
    }
    _prefetchedVideoId = nextTrack.videoId;
    _prefetchedLowDataMode = _lowDataMode;
    final expectedGen = _playGeneration;
    final expectedPrefetchGen = ++_prefetchGeneration;
    final lowData = _lowDataMode;
    unawaited(
      streamService
          .prefetchTrack(
            nextTrack.videoId,
            lowDataMode: lowData,
            shouldContinue: () =>
                !_disposed &&
                expectedGen == _playGeneration &&
                expectedPrefetchGen == _prefetchGeneration &&
                lowData == _lowDataMode,
          )
          .catchError((_) {}),
    );
  }

  Future<void> _loadDirectFallback(
    Track track,
    int gen, {
    required bool forceRefresh,
  }) async {
    if (forceRefresh) {
      streamService.invalidateVideo(track.videoId);
    }
    final sources = await streamService.resolveAudioSources(
      track.videoId,
      lowDataMode: _lowDataMode,
      forceRefresh: forceRefresh,
    );
    if (gen != _playGeneration || _disposed) return;

    Object? lastErr;
    for (final source in sources) {
      if (gen != _playGeneration || _disposed) return;
      try {
        await _player.setAudioSource(
          AudioSource.uri(
            source.url,
            headers: <String, String>{
              HttpHeaders.userAgentHeader: source.effectiveUserAgent,
            },
          ),
        );
        _currentAudioQualityLabel = source.qualityLabel;
        _currentLoudnessDb =
            source.loudnessDb ?? streamService.getCachedLoudnessDb(track.videoId);
        await _applyCurrentVolume();
        return;
      } catch (err) {
        lastErr = err;
      }
    }
    throw lastErr ?? StateError('Ses kaynağı yüklenemedi');
  }

  void _handleAsyncPlaybackError(Object err) {
    if (_disposed || _isLoadingSource) return;
    final track = currentTrack;
    if (track != null && _recoveredGeneration != _playGeneration) {
      _recoveredGeneration = _playGeneration;
      unawaited(_recoverAsyncPlayback(_playGeneration));
      return;
    }
    _isBuffering = false;
    _statusMessage =
        'playback error: ${sanitizeErrorMessage(err, fallback: 'Ses akışı kesildi')}';
    notifyListeners();
  }

  Future<void> _recoverAsyncPlayback(int gen) async {
    if (gen != _playGeneration || _disposed) return;
    final track = currentTrack;
    if (track == null) return;

    _isLoadingSource = true;
    _isBuffering = true;
    _statusMessage = 'retrying stream: ${track.title}';
    notifyListeners();

    try {
      await _loadDirectFallback(track, gen, forceRefresh: true);
      if (gen != _playGeneration || _disposed) return;
      unawaited(_player.play());
      _statusMessage = 'playing: ${track.title}';
    } catch (e) {
      if (gen != _playGeneration || _disposed) return;
      _isBuffering = false;
      _statusMessage =
          'playback error: ${sanitizeErrorMessage(e, fallback: 'Ses kaynağı yüklenemedi')}';
    } finally {
      if (gen == _playGeneration) {
        _isLoadingSource = false;
      }
    }
    if (gen == _playGeneration && !_disposed) {
      notifyListeners();
    }
  }

  Future<void> _appendSimilarTracks(String videoId) async {
    if (_isAppendingRadio || _disposed) return;
    _isAppendingRadio = true;
    try {
      final similar = await ytmClient.getSimilarTracks(videoId);
      if (_disposed) return;
      final existingIds = _queue.map((t) => t.videoId).toSet();
      final toAdd = similar
          .where((t) => !existingIds.contains(t.videoId) && !isTrackBlocked(t))
          .take(10);
      if (toAdd.isNotEmpty) {
        _queue.addAll(toAdd);
        notifyListeners();
        _prefetchNextTrack();
      }
    } catch (_) {
      // Non-fatal: radio expansion can fail silently.
    } finally {
      _isAppendingRadio = false;
    }
  }

  Future<void> togglePlayPause() async {
    if (currentTrack == null) return;
    if (_player.playing) {
      await _player.pause();
    } else {
      if (_player.processingState == ProcessingState.completed) {
        await _player.seek(Duration.zero);
      }
      await _player.play();
    }
  }

  Future<void> _handleTrackCompleted() async {
    if (_disposed) return;
    if (_sleepTimerEndOfTrack) {
      cancelSleepTimer();
      await _player.pause();
      _statusMessage = 'Uyku zamanlayıcısı: şarkı sonunda durduruldu';
      notifyListeners();
      return;
    }
    if (_repeatMode == RepeatMode.one && currentTrack != null) {
      _playGeneration++;
      _position = Duration.zero;
      _lastNotifiedPosition = Duration.zero;
      _lastNotifiedPositionSec = -1;
      if (!_disposed) {
        _positionNotifier.value = Duration.zero;
      }
      await _player.seek(Duration.zero);
      if (_disposed) return;
      unawaited(_player.play());
      notifyListeners();
      return;
    }
    await next(fromNaturalCompletion: true);
  }

  @visibleForTesting
  Future<void> debugHandleTrackCompleted() => _handleTrackCompleted();

  Future<void> next({bool fromNaturalCompletion = false}) async {
    if (_queue.isEmpty) return;
    if (_currentIndex + 1 < _queue.length) {
      _currentIndex++;
      await _playCurrentIndex();
      if (_autoRadio && _queue.length - _currentIndex <= 2) {
        final track = currentTrack;
        if (track != null) unawaited(_appendSimilarTracks(track.videoId));
      }
    } else if (_repeatMode == RepeatMode.all) {
      _currentIndex = 0;
      await _playCurrentIndex();
    } else if (_autoRadio && currentTrack != null) {
      await _appendSimilarTracks(currentTrack!.videoId);
      if (_currentIndex + 1 < _queue.length) {
        _currentIndex++;
        await _playCurrentIndex();
      }
    } else if (fromNaturalCompletion) {
      notifyListeners();
    }
  }

  Future<void> setRepeatMode(RepeatMode mode) async {
    _repeatMode = mode;
    final label = switch (mode) {
      RepeatMode.off => 'Kapalı',
      RepeatMode.all => 'Liste Tekrarı',
      RepeatMode.one => 'Tek Şarkı',
    };
    _statusMessage = 'tekrar modu: $label';
    notifyListeners();
    try {
      await localStore.setPref(prefRepeatMode, mode.name);
    } catch (_) {
      // Non-fatal persistence failure.
    }
  }

  Future<void> cycleRepeatMode() {
    final nextMode = switch (_repeatMode) {
      RepeatMode.off => RepeatMode.all,
      RepeatMode.all => RepeatMode.one,
      RepeatMode.one => RepeatMode.off,
    };
    return setRepeatMode(nextMode);
  }

  void setSleepTimerMinutes(int minutes) {
    _sleepTimer?.cancel();
    _sleepTimer = null;
    _sleepTimerEndOfTrack = false;
    if (minutes <= 0) {
      _sleepTimerDeadline = null;
      _sleepTimerRemainingNotifier.value = null;
      notifyListeners();
      return;
    }
    final duration = Duration(minutes: minutes);
    _sleepTimerDeadline = DateTime.now().add(duration);
    _sleepTimerRemainingNotifier.value = duration;
    _sleepTimer = Timer.periodic(
      const Duration(seconds: 1),
      (_) => _tickSleepTimer(),
    );
    _statusMessage = 'uyku zamanlayıcısı: $minutes dk';
    notifyListeners();
  }

  void _tickSleepTimer() {
    if (_disposed) {
      _sleepTimer?.cancel();
      _sleepTimer = null;
      return;
    }
    final deadline = _sleepTimerDeadline;
    if (deadline == null) {
      _sleepTimer?.cancel();
      _sleepTimer = null;
      _sleepTimerRemainingNotifier.value = null;
      notifyListeners();
      return;
    }
    final remaining = deadline.difference(DateTime.now());
    if (remaining <= Duration.zero) {
      _sleepTimer?.cancel();
      _sleepTimer = null;
      _sleepTimerDeadline = null;
      _sleepTimerRemainingNotifier.value = null;
      unawaited(_player.pause());
      _statusMessage = 'Uyku zamanlayıcısı süresi doldu — oynatma duraklatıldı';
      notifyListeners();
      return;
    }
    _sleepTimerRemainingNotifier.value = remaining;
  }

  void setSleepTimerEndOfTrack() {
    _sleepTimer?.cancel();
    _sleepTimer = null;
    _sleepTimerDeadline = null;
    _sleepTimerEndOfTrack = true;
    _sleepTimerRemainingNotifier.value = null;
    _statusMessage = 'uyku zamanlayıcısı: şarkı sonunda durdurulacak';
    notifyListeners();
  }

  void cancelSleepTimer() {
    final hadTimer = hasSleepTimer;
    _sleepTimer?.cancel();
    _sleepTimer = null;
    _sleepTimerDeadline = null;
    _sleepTimerEndOfTrack = false;
    _sleepTimerRemainingNotifier.value = null;
    if (hadTimer) {
      _statusMessage = 'uyku zamanlayıcısı iptal edildi';
      notifyListeners();
    }
  }

  Future<void> setLoudnessNormalizationEnabled(bool enabled) async {
    _loudnessNormalizationEnabled = enabled;
    _statusMessage =
        'ses dengeleme: ${enabled ? "AÇIK" : "KAPALI"}';
    await _applyCurrentVolume();
    notifyListeners();
    try {
      await localStore.setPref(prefLoudnessNormalization, enabled.toString());
    } catch (_) {
      // Non-fatal persistence failure.
    }
  }

  Future<void> toggleLoudnessNormalization() =>
      setLoudnessNormalizationEnabled(!_loudnessNormalizationEnabled);

  Future<void> _applyCurrentVolume() async {
    final double targetGain;
    if (!_loudnessNormalizationEnabled) {
      targetGain = 1.0;
    } else if (_currentLoudnessDb == null) {
      if (_appliedVolume == 1.0) return;
      targetGain = 1.0;
    } else {
      targetGain = StreamService.loudnessDbToLinearGain(_currentLoudnessDb);
    }
    try {
      await _player.setVolume(targetGain);
      _appliedVolume = targetGain;
    } catch (_) {
      // Non-fatal: player backend may not support setVolume in tests.
    }
  }

  Future<void> previous() async {
    if (_queue.isEmpty) return;
    if (_position.inSeconds > 4 || _currentIndex <= 0) {
      await seek(Duration.zero);
      return;
    }
    _currentIndex--;
    await _playCurrentIndex();
  }

  Future<void> seek(Duration position) => _player.seek(position);

  void toggleAutoRadio() {
    _autoRadio = !_autoRadio;
    _statusMessage = 'auto-radio: ${_autoRadio ? "ON" : "OFF"}';
    notifyListeners();
  }

  void toggleLowDataMode() {
    _lowDataMode = !_lowDataMode;
    _prefetchGeneration++;
    _prefetchedVideoId = null;
    _prefetchedLowDataMode = null;
    _statusMessage =
        'stream quality: ${_lowDataMode ? "LOW (battery/data saver)" : "HIGH"}';
    notifyListeners();
    if (_isPlaying) {
      _prefetchNextTrack();
    }
  }

  void addToQueue(Track track) {
    if (!_queue.any((t) => t.videoId == track.videoId)) {
      _queue.add(track);
      _statusMessage = 'queued: ${track.title}';
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _backupDebounceTimer?.cancel();
    _backupDebounceTimer = null;
    _sleepTimer?.cancel();
    _sleepTimer = null;
    _sleepTimerDeadline = null;
    _posSub?.cancel();
    _durSub?.cancel();
    _stateSub?.cancel();
    _eventSub?.cancel();
    _audioHandler?.dispose();
    _player.dispose();
    _positionNotifier.dispose();
    _sleepTimerRemainingNotifier.dispose();
    _activeSkipSegmentNotifier.dispose();
    sponsorBlockService.dispose();
    lyricsService.dispose();
    ytmClient.dispose();
    streamService.dispose();
    localStore.close();
    super.dispose();
  }
}
