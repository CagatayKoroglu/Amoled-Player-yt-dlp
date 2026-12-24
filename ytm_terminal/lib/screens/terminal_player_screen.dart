import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../models/track.dart';
import '../services/google_sync_service.dart';
import '../services/local_store.dart';
import '../services/lyrics_service.dart';
import '../services/player_controller.dart';
import '../services/sponsorblock_service.dart';
import '../services/update_service.dart';
import '../services/ytm_client.dart';
import '../theme/terminal_theme.dart';

class TerminalPlayerScreen extends StatefulWidget {
  final PlayerController controller;

  const TerminalPlayerScreen({super.key, required this.controller});

  @override
  State<TerminalPlayerScreen> createState() => _TerminalPlayerScreenState();
}

class _TerminalPlayerScreenState extends State<TerminalPlayerScreen> {
  static const MethodChannel _intentsChannel =
      MethodChannel('com.ytmterminal/intents');

  final TextEditingController _searchController = TextEditingController();
  final TextEditingController _artistSearchController = TextEditingController();
  final FocusNode _searchFocusNode = FocusNode();

  int _tabIndex = 0; // 0: Keşfet, 1: Sanatçılar, 2: Listeler, 3: Sıra
  int _discoverFilter = 0; // 0: Keşfet, 1: Önerilenler, 2: Son Dinlenenler, 3: Favoriler
  bool _showingSearch = false;

  // Artists tab & profile state
  int _artistsSubTab = 0; // 0: Son Çıkanlar, 1: Takip, 2: Engelli
  FollowedArtist? _selectedArtist;
  ArtistProfile? _selectedArtistProfile;
  int _artistProfileTab = 0; // 0: Son Şarkılar, 1: Popüler, 2: Tüm Şarkılar
  bool _loadingArtistDetail = false;

  // Playlist detail state inside Tab 2
  UserPlaylist? _selectedPlaylist;
  bool _showingFavorites = false;
  List<Track> _playlistTracks = [];
  String _lastSyncAddress = '';

  // Automatic GitHub update state (persisted via _c.getSavedPref / savePref)
  UpdateInfo? _detectedUpdate;
  bool _autoUpdateCheckEnabled = true;
  bool _autoUpdateDownloadEnabled = true;
  bool _autoDownloadingUpdate = false;
  double _autoDownloadProgress = 0.0;
  String? _verifiedCachedApkPath;
  String? _verifiedCachedApkVersion;
  String? _verifiedCachedApkSha256;
  String? _dismissedUpdateVersion;
  bool _startupUpdateFlowStarted = false;
  final Set<String> _autoDownloadAttemptedVersions = <String>{};
  int? _lastNonPositionSig;

  PlayerController get _c => widget.controller;

  UpdateInfo? get _effectiveUpdate {
    final detected = _detectedUpdate;
    if (detected != null && detected.hasUpdate) return detected;
    final ctrlUpdate = _c.availableUpdate;
    if (ctrlUpdate != null && ctrlUpdate.hasUpdate) return ctrlUpdate;
    return detected ?? ctrlUpdate;
  }

  bool _isUpdateReadyToInstall(UpdateInfo? info) {
    if (info == null || !info.hasUpdate) return false;
    if (_verifiedCachedApkPath == null ||
        _verifiedCachedApkVersion == null ||
        _verifiedCachedApkSha256 == null) {
      return false;
    }
    final expectedSha = UpdateService.extractSha256FromDigest(
      info.expectedSha256,
    );
    if (expectedSha == null || expectedSha != _verifiedCachedApkSha256) {
      return false;
    }
    try {
      return UpdateService.compareVersions(
            _verifiedCachedApkVersion!,
            info.latestVersion,
          ) ==
          0;
    } on FormatException {
      return false;
    }
  }

  @override
  void initState() {
    super.initState();
    _lastNonPositionSig = _computeNonPositionSig();
    _c.addListener(_onUpdate);
    _searchFocusNode.addListener(_onUpdate);
    _intentsChannel.setMethodCallHandler(_handleIntentCall);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        unawaited(_startAutoUpdateFlow());
        unawaited(_checkInitialIntentVideoId());
      }
    });
  }

  Future<dynamic> _handleIntentCall(MethodCall call) async {
    if (call.method == 'onVideoId') {
      final raw = call.arguments;
      if (raw is String && raw.trim().isNotEmpty) {
        await _playIncomingVideoId(raw.trim());
      }
    }
    return null;
  }

  Future<void> _checkInitialIntentVideoId() async {
    try {
      final rawId = await _intentsChannel.invokeMethod<String>(
        'getInitialVideoId',
      );
      if (!mounted || rawId == null || rawId.trim().isEmpty) return;
      await _playIncomingVideoId(rawId.trim());
    } catch (_) {
      // Intents channel may be unavailable on non-Android platforms or tests.
    }
  }

  Future<void> _playIncomingVideoId(String videoId) async {
    try {
      final ok = await _c.playVideoId(videoId);
      if (!mounted) return;
      _showSnack(
        ok ? 'Bağlantıdan oynatılıyor' : 'Geçersiz YouTube bağlantısı',
      );
    } catch (e) {
      if (!mounted) return;
      _showSnack(
        'Oynatma başlatılamadı: ${PlayerController.sanitizeErrorMessage(e)}',
      );
    }
  }

  int _computeNonPositionSig() {
    int trackListSig(List<Track> list) {
      var h = list.length;
      for (final t in list) {
        h = Object.hash(h, t.videoId);
      }
      return h;
    }

    int artistListSig(List<FollowedArtist> list) {
      var h = list.length;
      for (final a in list) {
        h = Object.hash(h, a.artistId);
      }
      return h;
    }

    int discoverArtistListSig(List<DiscoverArtist> list) {
      var h = list.length;
      for (final a in list) {
        h = Object.hash(h, a.artistId);
      }
      return h;
    }

    int playlistListSig(List<UserPlaylist> list) {
      var h = list.length;
      for (final p in list) {
        h = Object.hash(h, p.id, p.name, p.trackCount);
      }
      return h;
    }

    int blockedListSig(List<BlockedArtist> list) {
      var h = list.length;
      for (final b in list) {
        h = Object.hash(h, b.artistKey);
      }
      return h;
    }

    return Object.hashAll([
      _searchFocusNode.hasFocus,
      _c.currentTrack?.videoId,
      _c.currentTrack?.title,
      _c.currentTrack?.artist,
      _c.currentIndex,
      _c.isPlaying,
      _c.isBuffering,
      _c.isLoadingList,
      _c.isLoadingDiscover,
      _c.isLoadingArtists,
      _c.autoRadio,
      _c.lowDataMode,
      _c.repeatMode,
      _c.loudnessNormalizationEnabled,
      _c.hasSleepTimer,
      _c.sleepTimerEndOfTrack,
      _c.sponsorBlockMode,
      _c.audioCacheMaxMb,
      _c.audioCacheBytes,
      _c.isCurrentTrackCached,
      _c.isCachingCurrentTrack,
      _c.statusMessage,
      _c.currentAudioQualityLabel,
      _c.duration.inMilliseconds,
      _c.activeDiscoverGenre,
      _c.availableUpdate?.hasUpdate,
      _c.availableUpdate?.latestVersion,
      _c.availableUpdate?.expectedSha256,
      _c.isGoogleSyncConnected,
      _c.googleSyncStatus?.accountEmail,
      _c.googleSyncStatus?.lastSyncedAt,
      _c.hasPendingBackupRestore,
      _c.autoBackupAvailable,
      trackListSig(_c.queue),
      trackListSig(_c.recommendations),
      trackListSig(_c.discoverTrending),
      trackListSig(_c.discoverNewReleases),
      discoverArtistListSig(_c.discoverArtists),
      trackListSig(_c.searchResults),
      artistListSig(_c.searchArtistsResults),
      trackListSig(_c.favorites),
      trackListSig(_c.history),
      playlistListSig(_c.playlists),
      artistListSig(_c.followedArtists),
      blockedListSig(_c.blockedArtists),
      trackListSig(_c.followedLatestTracks),
      artistListSig(_c.artistSearchResults),
    ]);
  }

  void _onUpdate() {
    if (!mounted) return;
    final sig = _computeNonPositionSig();
    if (sig != _lastNonPositionSig) {
      _lastNonPositionSig = sig;
      setState(() {});
    }
    final ctrlUpdate = _c.availableUpdate;
    if (_startupUpdateFlowStarted &&
        ctrlUpdate != null &&
        ctrlUpdate.hasUpdate &&
        _detectedUpdate == null &&
        _autoUpdateDownloadEnabled &&
        UpdateService.hasValidSha256(ctrlUpdate) &&
        !_autoDownloadingUpdate &&
        !_autoDownloadAttemptedVersions.contains(ctrlUpdate.latestVersion)) {
      unawaited(_maybeAutoDownloadUpdate(ctrlUpdate));
    }
  }

  Future<void> _saveCachedApkPrefs({
    required String path,
    required String version,
    required String sha256,
  }) async {
    final normalizedSha =
        UpdateService.extractSha256FromDigest(sha256) ?? sha256.trim();
    await _c.savePref(UpdateService.prefDownloadedApkPath, path);
    await _c.savePref(UpdateService.prefDownloadedApkVersion, version);
    await _c.savePref(UpdateService.prefDownloadedApkSha256, normalizedSha);
    if (!mounted) return;
    setState(() {
      _verifiedCachedApkPath = path;
      _verifiedCachedApkVersion = version;
      _verifiedCachedApkSha256 = normalizedSha;
    });
  }

  Future<void> _clearCachedApkPrefs() async {
    await _c.savePref(UpdateService.prefDownloadedApkPath, '');
    await _c.savePref(UpdateService.prefDownloadedApkVersion, '');
    await _c.savePref(UpdateService.prefDownloadedApkSha256, '');
    if (!mounted) return;
    setState(() {
      _verifiedCachedApkPath = null;
      _verifiedCachedApkVersion = null;
      _verifiedCachedApkSha256 = null;
    });
  }

  Future<bool> _verifyCachedApkForInfo(UpdateInfo info) async {
    final path = _verifiedCachedApkPath ??
        await _c.getSavedPref(UpdateService.prefDownloadedApkPath);
    final version = _verifiedCachedApkVersion ??
        await _c.getSavedPref(UpdateService.prefDownloadedApkVersion);
    final sha = _verifiedCachedApkSha256 ??
        await _c.getSavedPref(UpdateService.prefDownloadedApkSha256);
    if (path == null || path.trim().isEmpty) return false;

    final verifiedPath = await _c.updateService.getVerifiedCachedApkPath(
      filePath: path,
      cachedVersion: version,
      cachedSha256: sha,
      latestInfo: info,
    );
    if (verifiedPath == null) {
      await _clearCachedApkPrefs();
      return false;
    }
    if (!mounted) return true;
    setState(() {
      _verifiedCachedApkPath = verifiedPath;
      _verifiedCachedApkVersion = info.latestVersion;
      _verifiedCachedApkSha256 =
          UpdateService.extractSha256FromDigest(info.expectedSha256);
    });
    return true;
  }

  Future<void> _startAutoUpdateFlow() async {
    if (_startupUpdateFlowStarted) return;
    _startupUpdateFlowStarted = true;
    try {
      final savedAutoCheck =
          await _c.getSavedPref(UpdateService.prefAutoUpdateCheck);
      final savedAutoDownload =
          await _c.getSavedPref(UpdateService.prefAutoUpdateDownload);
      final savedRepo = await _c.getSavedPref(UpdateService.prefGithubRepo);
      final lastCheckRaw =
          await _c.getSavedPref(UpdateService.prefLastUpdateCheckMs);
      final cachedPath =
          await _c.getSavedPref(UpdateService.prefDownloadedApkPath);
      final cachedVersion =
          await _c.getSavedPref(UpdateService.prefDownloadedApkVersion);
      final cachedSha =
          await _c.getSavedPref(UpdateService.prefDownloadedApkSha256);

      final autoCheck = UpdateService.parseBoolPref(
        savedAutoCheck,
        defaultValue: true,
      );
      final autoDownload = UpdateService.parseBoolPref(
        savedAutoDownload,
        defaultValue: true,
      );
      final repo = UpdateService.resolveGithubRepo(savedRepo);

      if (!mounted) return;
      setState(() {
        _autoUpdateCheckEnabled = autoCheck;
        _autoUpdateDownloadEnabled = autoDownload;
        if (cachedPath != null && cachedPath.trim().isNotEmpty) {
          _verifiedCachedApkPath = cachedPath.trim();
          _verifiedCachedApkVersion = cachedVersion?.trim();
          _verifiedCachedApkSha256 =
              UpdateService.extractSha256FromDigest(cachedSha);
        }
      });

      final current = _effectiveUpdate;
      if (current != null && current.hasUpdate) {
        final alreadyReady = await _verifyCachedApkForInfo(current);
        if (alreadyReady && mounted) {
          _dismissedUpdateVersion = null;
          setState(() {});
        }
      }

      if (UpdateService.shouldAutoCheck(
        enabled: autoCheck,
        lastCheckMsRaw: lastCheckRaw,
      )) {
        await _c.savePref(
          UpdateService.prefLastUpdateCheckMs,
          DateTime.now().millisecondsSinceEpoch.toString(),
        );
        final info = await _c.updateService.checkSilently(repo);
        if (!mounted || info == null) return;
        setState(() {
          _detectedUpdate = info;
        });
        if (info.hasUpdate) {
          final alreadyReady = await _verifyCachedApkForInfo(info);
          if (!alreadyReady && mounted) {
            await _maybeAutoDownloadUpdate(info);
          }
        }
        return;
      }

      final fallback = _effectiveUpdate;
      if (fallback != null &&
          fallback.hasUpdate &&
          !_isUpdateReadyToInstall(fallback)) {
        await _maybeAutoDownloadUpdate(fallback);
      }
    } catch (_) {
      // Background update checks must never interrupt startup or playback.
    }
  }

  Future<void> _maybeAutoDownloadUpdate(UpdateInfo info) async {
    if (!mounted) return;
    if (!_autoUpdateDownloadEnabled || _autoDownloadingUpdate) return;
    if (!info.hasUpdate) return;
    final url = (info.downloadUrl ?? '').trim();
    if (url.isEmpty || !UpdateService.hasValidSha256(info)) return;
    if (_isUpdateReadyToInstall(info)) return;
    if (_autoDownloadAttemptedVersions.contains(info.latestVersion)) return;

    _autoDownloadAttemptedVersions.add(info.latestVersion);
    final alreadyReady = await _verifyCachedApkForInfo(info);
    if (alreadyReady || !mounted) return;

    setState(() {
      _autoDownloadingUpdate = true;
      _autoDownloadProgress = 0.0;
    });
    try {
      final path = await _c.updateService.downloadVerifiedUpdate(
        info,
        onProgress: (progress) {
          if (!mounted) return;
          setState(() {
            _autoDownloadProgress = progress.clamp(0.0, 1.0);
          });
        },
      );
      final sha = UpdateService.extractSha256FromDigest(info.expectedSha256);
      if (sha != null) {
        await _saveCachedApkPrefs(
          path: path,
          version: info.latestVersion,
          sha256: sha,
        );
      }
      if (!mounted) return;
      setState(() {
        _autoDownloadingUpdate = false;
        _autoDownloadProgress = 1.0;
        _dismissedUpdateVersion = null;
      });
      _showUpdateReadySnack(info);
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _autoDownloadingUpdate = false;
      });
    }
  }

  Future<void> _installReadyUpdate(UpdateInfo info) async {
    final cachedPath = _verifiedCachedApkPath;
    if (cachedPath == null || cachedPath.isEmpty) {
      await _showUpdateDialog();
      return;
    }
    try {
      final verifiedPath = await _c.updateService.getVerifiedCachedApkPath(
        filePath: cachedPath,
        cachedVersion: _verifiedCachedApkVersion,
        cachedSha256: _verifiedCachedApkSha256,
        latestInfo: info,
      );
      if (verifiedPath == null) {
        await _clearCachedApkPrefs();
        if (!mounted) return;
        _showSnack('Önbellekteki APK doğrulanamadı, tekrar indirilecek.');
        await _showUpdateDialog();
        return;
      }
      if (!mounted) return;
      final canProceed = await _confirmSignatureMismatchIfNeeded(
        context: context,
        updateService: _c.updateService,
        apkPath: verifiedPath,
        onBackupNow: _c.backupLibraryNow,
      );
      if (!canProceed || !mounted) return;
      await _c.updateService.installApk(
        verifiedPath,
        expectedSha256: info.expectedSha256,
      );
      if (!mounted) return;
      _showSnack(
        'Android kurulum ekranı açıldı (güvenlik için 1 dokunuşla onaylayın).',
      );
    } catch (e) {
      if (!mounted) return;
      _showSnack(
        'Kurulum başlatılamadı: ${PlayerController.sanitizeErrorMessage(e)}',
      );
    }
  }

  void _showUpdateReadySnack(UpdateInfo info) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).clearSnackBars();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Row(
          children: [
            const Icon(
              Icons.verified_rounded,
              color: TerminalTheme.accent,
              size: 18,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                'v${info.latestVersion} indirildi ve doğrulandı. Android onayı için dokunun.',
                style: const TextStyle(
                  color: TerminalTheme.textPrimary,
                  fontSize: 12.5,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
          ],
        ),
        action: SnackBarAction(
          label: 'Güncelle',
          textColor: TerminalTheme.accent,
          onPressed: () {
            unawaited(_installReadyUpdate(info));
          },
        ),
        backgroundColor: TerminalTheme.surfaceElevated,
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(TerminalTheme.radiusMd),
          side: BorderSide(
            color: TerminalTheme.accent.withValues(alpha: 0.45),
          ),
        ),
        duration: const Duration(seconds: 6),
      ),
    );
  }

  @override
  void dispose() {
    _intentsChannel.setMethodCallHandler(null);
    _c.removeListener(_onUpdate);
    _searchFocusNode.removeListener(_onUpdate);
    _searchFocusNode.dispose();
    _searchController.dispose();
    _artistSearchController.dispose();
    super.dispose();
  }

  void _runSearch() {
    final q = _searchController.text.trim();
    if (q.isEmpty) {
      setState(() => _showingSearch = false);
      return;
    }
    final linkedVideoId = PlayerController.extractYoutubeVideoId(q);
    if (linkedVideoId != null) {
      HapticFeedback.selectionClick();
      _searchController.clear();
      setState(() => _showingSearch = false);
      FocusScope.of(context).unfocus();
      unawaited(_playIncomingVideoId(linkedVideoId));
      return;
    }
    HapticFeedback.selectionClick();
    setState(() {
      _showingSearch = true;
      _tabIndex = 0;
    });
    _c.search(q);
    FocusScope.of(context).unfocus();
  }

  void _clearSearch() {
    _searchController.clear();
    setState(() => _showingSearch = false);
  }

  Future<void> _openPlaylist(UserPlaylist playlist) async {
    final tracks = await _c.getPlaylistTracks(playlist.id);
    if (!mounted) return;
    setState(() {
      _selectedPlaylist = playlist;
      _showingFavorites = false;
      _playlistTracks = tracks;
    });
  }

  void _openFavorites() {
    setState(() {
      _selectedPlaylist = null;
      _showingFavorites = true;
      _playlistTracks = _c.favorites;
    });
  }

  void _closePlaylistDetail() {
    setState(() {
      _selectedPlaylist = null;
      _showingFavorites = false;
      _playlistTracks = [];
    });
  }

  Future<void> _showCreatePlaylistDialog({Track? addTrackAfter}) async {
    final createdName = await showDialog<String>(
      context: context,
      builder: (_) => const _CreatePlaylistDialog(),
    );

    if (createdName != null && createdName.isNotEmpty) {
      final id = await _c.createPlaylist(createdName);
      if (addTrackAfter != null) {
        await _c.addTrackToPlaylist(id, addTrackAfter);
        _showSnack('"$createdName" listesine eklendi');
      } else {
        _showSnack('"$createdName" listesi oluşturuldu');
      }
    }
  }

  Future<void> _showSettingsSheet() async {
    HapticFeedback.selectionClick();
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: TerminalTheme.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
        side: BorderSide(color: TerminalTheme.border),
      ),
      builder: (ctx) => AnimatedBuilder(
        animation: _c,
        builder: (ctx, _) {
          final effectiveUpdate = _effectiveUpdate;
          final hasUpdate = effectiveUpdate?.hasUpdate == true;
          final isReady = _isUpdateReadyToInstall(effectiveUpdate);
          final maxHeight = MediaQuery.of(ctx).size.height * 0.88;
          return SafeArea(
            child: ConstrainedBox(
              constraints: BoxConstraints(maxHeight: maxHeight),
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 20),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                  const _SheetHandle(),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      const Expanded(
                        child: Text(
                          'Ses ve Uygulama Ayarları',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: TerminalTheme.textPrimary,
                            fontSize: 16,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 3,
                        ),
                        decoration: BoxDecoration(
                          color: TerminalTheme.surfaceMuted,
                          borderRadius: BorderRadius.circular(
                            TerminalTheme.radiusPill,
                          ),
                          border: Border.all(color: TerminalTheme.border),
                        ),
                        child: const Text(
                          'v${UpdateService.appVersionFull}',
                          style: TextStyle(
                            fontFamily: TerminalTheme.monoFont,
                            color: TerminalTheme.textSecondary,
                            fontSize: 11,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 14),
                  _SettingsToggleTile(
                    icon: _c.lowDataMode
                        ? Icons.data_saver_on_rounded
                        : Icons.high_quality_rounded,
                    title: 'Ses Kalitesi',
                    subtitle: _c.lowDataMode
                        ? 'Pil & Veri Tasarrufu (düşük bit hızı)'
                        : 'Yüksek Kalite Ses',
                    value: !_c.lowDataMode,
                    activeLabel: _c.lowDataMode ? 'TASARRUF' : 'YÜKSEK',
                    onTap: () {
                      HapticFeedback.selectionClick();
                      _c.toggleLowDataMode();
                    },
                  ),
                  const SizedBox(height: 8),
                  _SettingsToggleTile(
                    icon: Icons.radio_rounded,
                    title: 'Otomatik Radyo',
                    subtitle: 'Sıra biterken benzer şarkıları otomatik ekle',
                    value: _c.autoRadio,
                    activeLabel: _c.autoRadio ? 'AÇIK' : 'KAPALI',
                    onTap: () {
                      HapticFeedback.selectionClick();
                      _c.toggleAutoRadio();
                    },
                  ),
                  const SizedBox(height: 8),
                  _SettingsToggleTile(
                    key: const Key('settings_loudness_toggle'),
                    icon: Icons.graphic_eq_rounded,
                    title: 'Ses Dengeleme',
                    subtitle: 'Şarkılar arası ses yüksekliğini otomatik dengeler',
                    value: _c.loudnessNormalizationEnabled,
                    activeLabel:
                        _c.loudnessNormalizationEnabled ? 'AÇIK' : 'KAPALI',
                    onTap: () {
                      HapticFeedback.selectionClick();
                      _c.toggleLoudnessNormalization();
                    },
                  ),
                  const SizedBox(height: 8),
                  Container(
                    key: const Key('settings_sponsorblock_card'),
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: TerminalTheme.surfaceElevated,
                      borderRadius: BorderRadius.circular(TerminalTheme.radiusMd),
                      border: Border.all(color: TerminalTheme.border),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Icon(
                              Icons.fast_forward_rounded,
                              color: _c.sponsorBlockMode == SponsorBlockMode.off
                                  ? TerminalTheme.textSecondary
                                  : TerminalTheme.accent,
                              size: 20,
                            ),
                            const SizedBox(width: 10),
                            const Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    'SponsorBlock',
                                    style: TextStyle(
                                      color: TerminalTheme.textPrimary,
                                      fontWeight: FontWeight.w600,
                                      fontSize: 14,
                                    ),
                                  ),
                                  SizedBox(height: 1),
                                  Text(
                                    'Müzik dışı bölüm & sponsor atlama (k-anonim)',
                                    style: TextStyle(
                                      color: TerminalTheme.textSecondary,
                                      fontSize: 11.5,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 10),
                        Row(
                          children: [
                            Expanded(
                              child: _SegmentButton(
                                key: const Key('settings_sb_off'),
                                label: 'Kapalı',
                                active:
                                    _c.sponsorBlockMode == SponsorBlockMode.off,
                                onTap: () {
                                  HapticFeedback.selectionClick();
                                  _c.setSponsorBlockMode(SponsorBlockMode.off);
                                },
                              ),
                            ),
                            const SizedBox(width: 6),
                            Expanded(
                              child: _SegmentButton(
                                key: const Key('settings_sb_prompt'),
                                label: 'Sor',
                                active: _c.sponsorBlockMode ==
                                    SponsorBlockMode.prompt,
                                onTap: () {
                                  HapticFeedback.selectionClick();
                                  _c.setSponsorBlockMode(
                                    SponsorBlockMode.prompt,
                                  );
                                },
                              ),
                            ),
                            const SizedBox(width: 6),
                            Expanded(
                              child: _SegmentButton(
                                key: const Key('settings_sb_auto'),
                                label: 'Otomatik',
                                active:
                                    _c.sponsorBlockMode == SponsorBlockMode.auto,
                                onTap: () {
                                  HapticFeedback.selectionClick();
                                  _c.setSponsorBlockMode(SponsorBlockMode.auto);
                                },
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 8),
                  Container(
                    key: const Key('settings_cache_tile'),
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: TerminalTheme.surfaceElevated,
                      borderRadius: BorderRadius.circular(TerminalTheme.radiusMd),
                      border: Border.all(color: TerminalTheme.border),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(
                          children: [
                            Icon(
                              Icons.offline_pin_rounded,
                              color: _c.audioCacheMaxMb > 0
                                  ? TerminalTheme.accent
                                  : TerminalTheme.textSecondary,
                              size: 20,
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  const Text(
                                    'Çevrimdışı Ses Önbelleği',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      color: TerminalTheme.textPrimary,
                                      fontWeight: FontWeight.w600,
                                      fontSize: 14,
                                    ),
                                  ),
                                  const SizedBox(height: 1),
                                  Text(
                                    _c.audioCacheMaxMb <= 0
                                        ? '${_formatCacheBytes(_c.audioCacheBytes)} • Kapalı'
                                        : '${_formatCacheBytes(_c.audioCacheBytes)} / ${_formatCacheLimitMb(_c.audioCacheMaxMb)}',
                                    key: const Key('settings_cache_usage_text'),
                                    style: const TextStyle(
                                      fontFamily: TerminalTheme.monoFont,
                                      color: TerminalTheme.textSecondary,
                                      fontSize: 11.5,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(width: 6),
                            TextButton(
                              key: const Key('settings_cache_clear_btn'),
                              style: TextButton.styleFrom(
                                foregroundColor: TerminalTheme.danger,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                  vertical: 6,
                                ),
                                minimumSize: Size.zero,
                                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                              ),
                              onPressed: _c.audioCacheBytes > 0
                                  ? () async {
                                      HapticFeedback.selectionClick();
                                      await _c.clearAudioCache();
                                      _showSnack('Önbellek temizlendi');
                                    }
                                  : null,
                              child: const Text(
                                'Önbelleği Temizle',
                                style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 10),
                        Row(
                          children: [
                            for (var i = 0;
                                i <
                                    PlayerController
                                        .audioCacheLimitOptionsMb.length;
                                i++) ...[
                              if (i > 0) const SizedBox(width: 5),
                              Expanded(
                                child: _SegmentButton(
                                  key: Key(
                                    'settings_cache_limit_${PlayerController.audioCacheLimitOptionsMb[i]}',
                                  ),
                                  label: _formatCacheLimitMb(
                                    PlayerController
                                        .audioCacheLimitOptionsMb[i],
                                  ),
                                  active: _c.audioCacheMaxMb ==
                                      PlayerController
                                          .audioCacheLimitOptionsMb[i],
                                  onTap: () {
                                    HapticFeedback.selectionClick();
                                    _c.setAudioCacheMaxMb(
                                      PlayerController
                                          .audioCacheLimitOptionsMb[i],
                                    );
                                  },
                                ),
                              ),
                            ],
                          ],
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 12),
                  const Divider(height: 1, color: TerminalTheme.border),
                  const SizedBox(height: 8),
                  ListTile(
                    key: const Key('settings_sleep_timer_tile'),
                    contentPadding: const EdgeInsets.symmetric(horizontal: 4),
                    leading: Icon(
                      Icons.bedtime_rounded,
                      color: _c.hasSleepTimer
                          ? TerminalTheme.accent
                          : TerminalTheme.textSecondary,
                    ),
                    title: const Text(
                      'Uyku Zamanlayıcısı',
                      style: TextStyle(
                        color: TerminalTheme.textPrimary,
                        fontWeight: FontWeight.w600,
                        fontSize: 14,
                      ),
                    ),
                    subtitle: ValueListenableBuilder<Duration?>(
                      valueListenable: _c.sleepTimerRemaining,
                      builder: (_, rem, __) {
                        final text = _c.sleepTimerEndOfTrack
                            ? 'Şarkı sonunda durdurulacak'
                            : rem != null
                                ? '${_formatSleepRemaining(rem)} kaldı'
                                : 'Kapalı';
                        return Text(
                          text,
                          style: const TextStyle(
                            color: TerminalTheme.textSecondary,
                            fontSize: 12,
                          ),
                        );
                      },
                    ),
                    trailing: const Icon(
                      Icons.chevron_right_rounded,
                      color: TerminalTheme.textMuted,
                    ),
                    onTap: () {
                      Navigator.pop(ctx);
                      _showSleepTimerSheet(context, _c, _showSnack);
                    },
                  ),
                  ListTile(
                    contentPadding: const EdgeInsets.symmetric(horizontal: 4),
                    leading: Icon(
                      Icons.verified_user_outlined,
                      color: _c.isGoogleSyncConnected
                          ? TerminalTheme.accent
                          : TerminalTheme.textSecondary,
                    ),
                    title: const Text(
                      'Google Hesabı Güvenli Eşitleme',
                      style: TextStyle(
                        color: TerminalTheme.textPrimary,
                        fontWeight: FontWeight.w600,
                        fontSize: 14,
                      ),
                    ),
                    subtitle: Text(
                      _c.isGoogleSyncConnected
                          ? (_c.googleSyncStatus?.accountEmail ?? 'Bağlı')
                          : 'Favori, liste ve sanatçıları güvenle eşitle',
                      style: const TextStyle(
                        color: TerminalTheme.textSecondary,
                        fontSize: 12,
                      ),
                    ),
                    trailing: const Icon(
                      Icons.chevron_right_rounded,
                      color: TerminalTheme.textMuted,
                    ),
                    onTap: () {
                      Navigator.pop(ctx);
                      _showSyncSheet();
                    },
                  ),
                  ListTile(
                    contentPadding: const EdgeInsets.symmetric(horizontal: 4),
                    leading: Icon(
                      Icons.system_update_alt_rounded,
                      color: hasUpdate
                          ? TerminalTheme.accent
                          : TerminalTheme.textSecondary,
                    ),
                    title: Text(
                      isReady
                          ? 'Güncelleme Kuruluma Hazır (v${effectiveUpdate!.latestVersion})'
                          : hasUpdate
                              ? 'Yeni Güncelleme Hazır (v${effectiveUpdate!.latestVersion})'
                              : 'Güncellemeleri Kontrol Et',
                      style: TextStyle(
                        color: hasUpdate
                            ? TerminalTheme.accent
                            : TerminalTheme.textPrimary,
                        fontWeight: FontWeight.w600,
                        fontSize: 14,
                      ),
                    ),
                    subtitle: Text(
                      isReady
                          ? 'SHA-256 doğrulandı • Android 1 dokunuş onay ister'
                          : 'Otomatik GitHub Releases kontrolü (${UpdateService.defaultGithubRepo})',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: TerminalTheme.textSecondary,
                        fontSize: 12,
                      ),
                    ),
                    trailing: const Icon(
                      Icons.chevron_right_rounded,
                      color: TerminalTheme.textMuted,
                    ),
                    onTap: () {
                      Navigator.pop(ctx);
                      _showUpdateDialog();
                    },
                  ),
                ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  Future<void> _showSyncSheet() async {
    HapticFeedback.selectionClick();
    final hasSavedToken = await _c.hasSavedGithubToken();
    final savedAddr =
        await _c.getSavedPref('lan_sync_addr') ?? _lastSyncAddress;
    if (!mounted) return;

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: TerminalTheme.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
        side: BorderSide(color: TerminalTheme.border),
      ),
      builder: (_) => _SyncSheet(
        controller: _c,
        hasSavedGithubToken: hasSavedToken,
        initialLanAddr: savedAddr,
        onLanAddrSaved: (addr) {
          _lastSyncAddress = addr;
          _c.savePref('lan_sync_addr', addr);
        },
        onMessage: _showSnack,
      ),
    );
  }

  Future<void> _showUpdateDialog() async {
    HapticFeedback.selectionClick();
    final savedRepo = await _c.getSavedPref(UpdateService.prefGithubRepo) ?? '';
    final savedDirectUrl = await _c.getSavedPref('direct_apk_url') ?? '';
    final savedAutoCheck =
        await _c.getSavedPref(UpdateService.prefAutoUpdateCheck);
    final savedAutoDownload =
        await _c.getSavedPref(UpdateService.prefAutoUpdateDownload);
    final cachedPath = _verifiedCachedApkPath ??
        await _c.getSavedPref(UpdateService.prefDownloadedApkPath);
    final cachedVersion = _verifiedCachedApkVersion ??
        await _c.getSavedPref(UpdateService.prefDownloadedApkVersion);
    final cachedSha = _verifiedCachedApkSha256 ??
        await _c.getSavedPref(UpdateService.prefDownloadedApkSha256);

    final autoCheck = UpdateService.parseBoolPref(
      savedAutoCheck,
      defaultValue: _autoUpdateCheckEnabled,
    );
    final autoDownload = UpdateService.parseBoolPref(
      savedAutoDownload,
      defaultValue: _autoUpdateDownloadEnabled,
    );
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (_) => _UpdateDialog(
        updateService: _c.updateService,
        initialRepo: savedRepo,
        initialDirectUrl: savedDirectUrl,
        initialUpdate: _effectiveUpdate,
        initialAutoCheck: autoCheck,
        initialAutoDownload: autoDownload,
        initialCachedApkPath: cachedPath,
        initialCachedApkVersion: cachedVersion,
        initialCachedApkSha256: cachedSha,
        onSaveRepo: (repo) => _c.savePref(UpdateService.prefGithubRepo, repo),
        onSaveDirectUrl: (url) => _c.savePref('direct_apk_url', url),
        onSaveAutoCheck: (enabled) async {
          await _c.savePref(
            UpdateService.prefAutoUpdateCheck,
            enabled.toString(),
          );
          if (mounted) {
            setState(() => _autoUpdateCheckEnabled = enabled);
          }
        },
        onSaveAutoDownload: (enabled) async {
          await _c.savePref(
            UpdateService.prefAutoUpdateDownload,
            enabled.toString(),
          );
          if (mounted) {
            setState(() => _autoUpdateDownloadEnabled = enabled);
          }
          final current = _effectiveUpdate;
          if (enabled && current != null && current.hasUpdate) {
            unawaited(_maybeAutoDownloadUpdate(current));
          }
        },
        onUpdateFound: (info) {
          _c.savePref(
            UpdateService.prefLastUpdateCheckMs,
            DateTime.now().millisecondsSinceEpoch.toString(),
          );
          if (mounted) {
            setState(() {
              _detectedUpdate = info;
              if (info.hasUpdate) {
                _dismissedUpdateVersion = null;
              }
            });
          }
        },
        onApkCached: (path, version, sha256) => _saveCachedApkPrefs(
          path: path,
          version: version,
          sha256: sha256,
        ),
        onCacheInvalidated: _clearCachedApkPrefs,
        onBackupLibraryNow: _c.backupLibraryNow,
      ),
    );
  }

  Future<void> _openNowPlayingSheet() async {
    if (_c.currentTrack == null) return;
    HapticFeedback.selectionClick();
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: TerminalTheme.bg,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
        side: BorderSide(color: TerminalTheme.border),
      ),
      builder: (ctx) => _NowPlayingSheet(
        controller: _c,
        onOpenArtist: (track) {
          Navigator.pop(ctx);
          if (track.artistId != null && track.artistId!.isNotEmpty) {
            _openArtistDetail(
              FollowedArtist(artistId: track.artistId!, name: track.artist),
            );
          } else {
            _searchController.text = track.artist;
            _runSearch();
          }
        },
        onOpenTrackActions: (track) {
          Navigator.pop(ctx);
          _showTrackActions(track);
        },
        onOpenQueue: () {
          Navigator.pop(ctx);
          setState(() {
            _tabIndex = 3;
            _selectedArtist = null;
          });
        },
        onMessage: _showSnack,
      ),
    );
  }

  Future<void> _confirmDeletePlaylist(UserPlaylist pl) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: TerminalTheme.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(TerminalTheme.radiusLg),
          side: const BorderSide(color: TerminalTheme.border),
        ),
        title: const Text(
          'Listeyi Sil',
          style: TextStyle(
            color: TerminalTheme.textPrimary,
            fontSize: 16,
            fontWeight: FontWeight.w700,
          ),
        ),
        content: Text(
          '"${pl.name}" listesini silmek istediğinize emin misiniz?',
          style: const TextStyle(
            color: TerminalTheme.textSecondary,
            fontSize: 13.5,
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text(
              'İptal',
              style: TextStyle(color: TerminalTheme.textSecondary),
            ),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text(
              'Sil',
              style: TextStyle(
                color: TerminalTheme.danger,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      await _c.deletePlaylist(pl.id);
      _showSnack('"${pl.name}" silindi');
    }
  }

  void _showTrackActions(Track track) {
    HapticFeedback.selectionClick();
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: TerminalTheme.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
        side: BorderSide(color: TerminalTheme.border),
      ),
      builder: (ctx) {
        final playlists = _c.playlists;
        final maxHeight = MediaQuery.of(ctx).size.height * 0.75;
        return SafeArea(
          child: ConstrainedBox(
            constraints: BoxConstraints(maxHeight: maxHeight),
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 18),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const _SheetHandle(),
                  const SizedBox(height: 12),
                  Text(
                    track.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: TerminalTheme.textPrimary,
                      fontWeight: FontWeight.w700,
                      fontSize: 15.5,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    '${track.artist}  •  ${track.formattedDuration}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: TerminalTheme.textSecondary,
                      fontSize: 12.5,
                    ),
                  ),
                  const SizedBox(height: 12),
                  const Divider(height: 1, color: TerminalTheme.border),
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(
                      Icons.playlist_play_rounded,
                      color: TerminalTheme.accent,
                    ),
                    title: const Text(
                      'Sıraya Ekle',
                      style: TextStyle(color: TerminalTheme.textPrimary),
                    ),
                    onTap: () {
                      _c.addToQueue(track);
                      Navigator.pop(ctx);
                      _showSnack('Sıraya eklendi');
                    },
                  ),
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(
                      _c.isFavorite(track.videoId)
                          ? Icons.star_rounded
                          : Icons.star_outline_rounded,
                      color: TerminalTheme.accent,
                    ),
                    title: Text(
                      _c.isFavorite(track.videoId)
                          ? 'Favorilerden Çıkar'
                          : 'Favorilere Ekle',
                      style: const TextStyle(color: TerminalTheme.textPrimary),
                    ),
                    onTap: () async {
                      Navigator.pop(ctx);
                      await _c.toggleFavorite(track);
                    },
                  ),
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(
                      _c.isFollowingArtist(track.artistId, track.artist)
                          ? Icons.person_remove_rounded
                          : Icons.person_add_alt_1_rounded,
                      color: TerminalTheme.accent,
                    ),
                    title: Text(
                      _c.isFollowingArtist(track.artistId, track.artist)
                          ? 'Takibi Bırak (${track.artist})'
                          : 'Sanatçıyı Takip Et (${track.artist})',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(color: TerminalTheme.textPrimary),
                    ),
                    onTap: () async {
                      Navigator.pop(ctx);
                      try {
                        final followed = await _c.toggleFollowArtist(
                          artistId: track.artistId,
                          artistName: track.artist,
                        );
                        _showSnack(
                          followed
                              ? '${track.artist} takip ediliyor'
                              : '${track.artist} takipten çıkarıldı',
                        );
                      } catch (e) {
                        _showSnack(
                          'İşlem başarısız: ${PlayerController.sanitizeErrorMessage(e)}',
                        );
                      }
                    },
                  ),
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(
                      Icons.block_rounded,
                      color: TerminalTheme.danger,
                    ),
                    title: Text(
                      'Sanatçıyı Engelle (${track.artist})',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(color: TerminalTheme.danger),
                    ),
                    onTap: () {
                      Navigator.pop(ctx);
                      _confirmAndBlockArtist(
                        artistId: track.artistId,
                        artistName: track.artist,
                      );
                    },
                  ),
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(
                      Icons.add_circle_outline_rounded,
                      color: TerminalTheme.accent,
                    ),
                    title: const Text(
                      'Yeni Liste Oluştur ve Ekle',
                      style: TextStyle(
                        color: TerminalTheme.accent,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    onTap: () {
                      Navigator.pop(ctx);
                      _showCreatePlaylistDialog(addTrackAfter: track);
                    },
                  ),
                  if (playlists.isNotEmpty) ...[
                    const Padding(
                      padding: EdgeInsets.only(top: 6, bottom: 4),
                      child: Text(
                        'LİSTELERİME EKLE',
                        style: TextStyle(
                          fontFamily: TerminalTheme.monoFont,
                          color: TerminalTheme.textMuted,
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    ...playlists.map(
                      (pl) => ListTile(
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        leading: const Icon(
                          Icons.queue_music_rounded,
                          color: TerminalTheme.textSecondary,
                        ),
                        title: Text(
                          pl.name,
                          style: const TextStyle(
                            color: TerminalTheme.textPrimary,
                          ),
                        ),
                        trailing: Text(
                          '${pl.trackCount}',
                          style: const TextStyle(
                            fontFamily: TerminalTheme.monoFont,
                            color: TerminalTheme.textMuted,
                          ),
                        ),
                        onTap: () async {
                          await _c.addTrackToPlaylist(pl.id, track);
                          if (ctx.mounted) Navigator.pop(ctx);
                          _showSnack('"${pl.name}" listesine eklendi');
                        },
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Future<void> _showArtistActions(FollowedArtist artist) async {
    HapticFeedback.mediumImpact();
    final followed = _c.isFollowingArtist(artist.artistId, artist.name);
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: TerminalTheme.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
        side: BorderSide(color: TerminalTheme.border),
      ),
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Center(
                child: Container(
                  width: 36,
                  height: 4,
                  margin: const EdgeInsets.only(bottom: 14),
                  decoration: BoxDecoration(
                    color: TerminalTheme.border,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
              Text(
                artist.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  color: TerminalTheme.textPrimary,
                  fontWeight: FontWeight.w700,
                  fontSize: 16,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                followed ? 'Takip ediliyor' : 'Sanatçı işlemleri',
                style: const TextStyle(
                  color: TerminalTheme.textMuted,
                  fontSize: 12,
                ),
              ),
              const SizedBox(height: 12),
              const Divider(height: 1, color: TerminalTheme.border),
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(
                  Icons.person_rounded,
                  color: TerminalTheme.accent,
                ),
                title: const Text(
                  'Profili Aç',
                  style: TextStyle(color: TerminalTheme.textPrimary),
                ),
                onTap: () {
                  Navigator.pop(ctx);
                  _openArtistDetail(artist);
                },
              ),
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: Icon(
                  followed
                      ? Icons.person_remove_rounded
                      : Icons.person_add_alt_1_rounded,
                  color: TerminalTheme.accent,
                ),
                title: Text(
                  followed ? 'Takibi Bırak' : 'Takip Et',
                  style: const TextStyle(color: TerminalTheme.textPrimary),
                ),
                onTap: () async {
                  Navigator.pop(ctx);
                  if (followed) {
                    await _c.unfollowArtist(artist.artistId);
                    _showSnack('${artist.name} takipten çıkarıldı');
                  } else {
                    await _c.followArtist(artist);
                    _showSnack('${artist.name} takip ediliyor');
                  }
                },
              ),
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(
                  Icons.block_rounded,
                  color: TerminalTheme.danger,
                ),
                title: const Text(
                  'Sanatçıyı Engelle',
                  style: TextStyle(color: TerminalTheme.danger),
                ),
                onTap: () {
                  Navigator.pop(ctx);
                  _confirmAndBlockArtist(
                    artistId: artist.artistId,
                    artistName: artist.name,
                  );
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _confirmAndBlockArtist({
    String? artistId,
    required String artistName,
    bool closeProfileOnBlock = false,
  }) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: TerminalTheme.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(TerminalTheme.radiusLg),
          side: const BorderSide(color: TerminalTheme.border),
        ),
        title: const Text(
          'Sanatçıyı Engelle',
          style: TextStyle(
            color: TerminalTheme.textPrimary,
            fontSize: 16,
            fontWeight: FontWeight.w700,
          ),
        ),
        content: Text(
          '"$artistName" engellensin mi?\n\nŞarkıları Keşfet, Öneriler, Arama, Radyo ve Sıra listelerinden gizlenecek.',
          style: const TextStyle(
            color: TerminalTheme.textSecondary,
            fontSize: 13.5,
            height: 1.4,
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text(
              'Vazgeç',
              style: TextStyle(color: TerminalTheme.textMuted),
            ),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: TerminalTheme.danger,
              foregroundColor: TerminalTheme.textPrimary,
              elevation: 0,
              shape: const StadiumBorder(),
            ),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text(
              'Engelle',
              style: TextStyle(fontWeight: FontWeight.w700),
            ),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    HapticFeedback.selectionClick();
    final blocked = await _c.blockArtist(
      artistId: artistId,
      artistName: artistName,
    );
    if (!mounted) return;
    if (closeProfileOnBlock) {
      setState(() => _selectedArtist = null);
    }
    ScaffoldMessenger.of(context).clearSnackBars();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          '${blocked.name} engellendi',
          style: const TextStyle(color: TerminalTheme.textPrimary),
        ),
        action: SnackBarAction(
          label: 'Geri Al',
          textColor: TerminalTheme.accent,
          onPressed: () => _c.unblockArtist(blocked),
        ),
        duration: const Duration(seconds: 4),
      ),
    );
  }

  void _showSnack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).clearSnackBars();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Row(
          children: [
            Container(
              width: 6,
              height: 6,
              decoration: const BoxDecoration(
                color: TerminalTheme.accent,
                shape: BoxShape.circle,
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                msg,
                style: const TextStyle(
                  color: TerminalTheme.textPrimary,
                  fontSize: 13,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
          ],
        ),
        backgroundColor: TerminalTheme.surfaceElevated,
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(TerminalTheme.radiusMd),
          side: const BorderSide(color: TerminalTheme.border),
        ),
        duration: const Duration(seconds: 2),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: TerminalTheme.bg,
      body: SafeArea(
        child: Column(
          children: [
            _buildTopBar(),
            _buildBackupRestoreBanner(),
            _buildUpdateBanner(),
            Expanded(child: _buildBody()),
            _buildMiniPlayer(),
            _buildBottomNav(),
          ],
        ),
      ),
    );
  }

  Widget _buildBackupRestoreBanner() {
    if (!_c.hasPendingBackupRestore) return const SizedBox.shrink();
    return Container(
      key: const Key('backup_restore_banner'),
      margin: const EdgeInsets.fromLTRB(12, 8, 12, 2),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
      decoration: BoxDecoration(
        color: TerminalTheme.accentDim,
        borderRadius: BorderRadius.circular(TerminalTheme.radiusMd),
        border: Border.all(
          color: TerminalTheme.accent.withValues(alpha: 0.6),
        ),
      ),
      child: Row(
        children: [
          const Icon(
            Icons.restore_rounded,
            color: TerminalTheme.accent,
            size: 18,
          ),
          const SizedBox(width: 10),
          const Expanded(
            child: Text(
              'Önceki yedeğiniz bulundu — takip ettiğiniz sanatçılar ve listeler',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: TerminalTheme.textPrimary,
                fontSize: 12,
                fontWeight: FontWeight.w600,
                height: 1.3,
              ),
            ),
          ),
          const SizedBox(width: 8),
          TextButton(
            key: const Key('backup_restore_cta'),
            style: TextButton.styleFrom(
              backgroundColor: TerminalTheme.accent,
              foregroundColor: TerminalTheme.bg,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              minimumSize: Size.zero,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              shape: const StadiumBorder(),
            ),
            onPressed: () async {
              try {
                final count = await _c.restoreLibraryFromDevice();
                if (!mounted) return;
                _showSnack(
                  count > 0
                      ? '$count öğe cihaz yedeğinden geri yüklendi'
                      : 'Yedek geri yüklendi',
                );
              } catch (e) {
                if (!mounted) return;
                _showSnack(
                  'Geri yükleme hatası: ${PlayerController.sanitizeErrorMessage(e)}',
                );
              }
            },
            child: const Text(
              'Geri Yükle',
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w800,
              ),
            ),
          ),
          const SizedBox(width: 4),
          TextButton(
            key: const Key('backup_restore_dismiss'),
            style: TextButton.styleFrom(
              foregroundColor: TerminalTheme.textSecondary,
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
              minimumSize: Size.zero,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            onPressed: _c.dismissPendingBackupRestore,
            child: const Text(
              'Kapat',
              style: TextStyle(fontSize: 11.5),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildUpdateBanner() {
    final info = _effectiveUpdate;
    if (info == null || !info.hasUpdate) return const SizedBox.shrink();
    if (_dismissedUpdateVersion == info.latestVersion &&
        !_autoDownloadingUpdate) {
      return const SizedBox.shrink();
    }
    final isReady = _isUpdateReadyToInstall(info);
    final hasSha = UpdateService.hasValidSha256(info);
    final pct = (_autoDownloadProgress * 100).round();

    return Container(
      key: const Key('auto_update_banner'),
      margin: const EdgeInsets.fromLTRB(12, 8, 12, 2),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
      decoration: BoxDecoration(
        color: isReady ? TerminalTheme.accentDim : TerminalTheme.surface,
        borderRadius: BorderRadius.circular(TerminalTheme.radiusMd),
        border: Border.all(
          color: isReady
              ? TerminalTheme.accent.withValues(alpha: 0.65)
              : TerminalTheme.border,
        ),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Icon(
                isReady
                    ? Icons.verified_rounded
                    : _autoDownloadingUpdate
                        ? Icons.downloading_rounded
                        : Icons.system_update_alt_rounded,
                color: TerminalTheme.accent,
                size: 18,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: InkWell(
                  borderRadius: BorderRadius.circular(6),
                  onTap: _showUpdateDialog,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        isReady
                            ? 'v${info.latestVersion} kuruluma hazır'
                            : _autoDownloadingUpdate
                                ? 'v${info.latestVersion} indiriliyor (%$pct)'
                                : 'Yeni sürüm hazır: v${info.latestVersion}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: TerminalTheme.textPrimary,
                          fontSize: 12.5,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 1),
                      Text(
                        isReady
                            ? 'SHA-256 doğrulandı • Android 1 dokunuş onay ister'
                            : _autoDownloadingUpdate
                                ? 'SHA-256 doğrulamasıyla arka planda indiriliyor'
                                : hasSha
                                    ? 'SHA-256 doğrulamalı GitHub güncellemesi'
                                    : 'Doğrulama özeti eksik • Onay gerekir',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: TerminalTheme.textSecondary,
                          fontSize: 10.5,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(width: 8),
              if (!_autoDownloadingUpdate)
                TextButton(
                  key: const Key('auto_update_banner_cta'),
                  style: TextButton.styleFrom(
                    backgroundColor: TerminalTheme.accent,
                    foregroundColor: TerminalTheme.bg,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 6,
                    ),
                    minimumSize: Size.zero,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    shape: const StadiumBorder(),
                  ),
                  onPressed: () {
                    if (isReady) {
                      unawaited(_installReadyUpdate(info));
                    } else {
                      _showUpdateDialog();
                    }
                  },
                  child: const Text(
                    'Güncelle',
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                ),
              if (!_autoDownloadingUpdate) ...[
                const SizedBox(width: 2),
                IconButton(
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(
                    minWidth: 26,
                    minHeight: 26,
                  ),
                  iconSize: 16,
                  tooltip: 'Kapat',
                  color: TerminalTheme.textMuted,
                  icon: const Icon(Icons.close_rounded),
                  onPressed: () {
                    setState(() {
                      _dismissedUpdateVersion = info.latestVersion;
                    });
                  },
                ),
              ],
            ],
          ),
          if (_autoDownloadingUpdate) ...[
            const SizedBox(height: 6),
            ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: LinearProgressIndicator(
                value: _autoDownloadProgress.clamp(0.05, 1.0),
                backgroundColor: TerminalTheme.bg,
                color: TerminalTheme.accent,
                minHeight: 3.5,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildTopBar() {
    final hasUpdate = _effectiveUpdate?.hasUpdate == true;
    final syncConnected = _c.isGoogleSyncConnected;
    final hasError = !_c.isBuffering &&
        _c.statusMessage != null &&
        _c.statusMessage!.startsWith('playback error:');

    final statusColor = hasError
        ? TerminalTheme.danger
        : _c.isBuffering
            ? TerminalTheme.info
            : TerminalTheme.accent;

    return Container(
      padding: const EdgeInsets.fromLTRB(16, 10, 12, 10),
      decoration: const BoxDecoration(
        color: TerminalTheme.bg,
        border: Border(
          bottom: BorderSide(color: TerminalTheme.border, width: 0.75),
        ),
      ),
      child: Row(
        children: [
          Expanded(
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 8,
                  height: 8,
                  decoration: BoxDecoration(
                    color: statusColor,
                    shape: BoxShape.circle,
                    boxShadow: [
                      BoxShadow(
                        color: statusColor.withValues(alpha: 0.55),
                        blurRadius: 6,
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 9),
                const Text(
                  'YTM',
                  style: TextStyle(
                    color: TerminalTheme.textPrimary,
                    fontWeight: FontWeight.w800,
                    fontSize: 18,
                    letterSpacing: -0.4,
                  ),
                ),
                const SizedBox(width: 6),
                Flexible(
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: TerminalTheme.surface,
                      borderRadius: BorderRadius.circular(
                        TerminalTheme.radiusPill,
                      ),
                      border: Border.all(color: TerminalTheme.border),
                    ),
                    child: const Text(
                      'v${UpdateService.appVersion}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontFamily: TerminalTheme.monoFont,
                        color: TerminalTheme.textMuted,
                        fontSize: 10,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          _HeaderIconPill(
            key: const Key('header_sync_btn'),
            icon: syncConnected
                ? Icons.cloud_done_rounded
                : Icons.cloud_sync_rounded,
            tooltip: 'Güvenli Eşitleme',
            showBadgeDot: syncConnected,
            active: syncConnected,
            onTap: _showSyncSheet,
          ),
          const SizedBox(width: 8),
          _HeaderIconPill(
            key: const Key('header_update_btn'),
            icon: Icons.system_update_alt_rounded,
            tooltip: 'Güncelleme',
            showBadgeDot: hasUpdate,
            active: hasUpdate,
            onTap: _showUpdateDialog,
          ),
          const SizedBox(width: 8),
          _HeaderIconPill(
            key: const Key('header_settings_btn'),
            icon: Icons.tune_rounded,
            tooltip: 'Ses ve Radyo Ayarları',
            active: _c.lowDataMode || !_c.autoRadio,
            onTap: _showSettingsSheet,
          ),
        ],
      ),
    );
  }

  Widget _buildBody() {
    if (_selectedArtist != null) return _buildArtistProfileView();
    if (_tabIndex == 0) return _buildDiscoverTab();
    if (_tabIndex == 1) return _buildArtistsTab();
    if (_tabIndex == 2) return _buildPlaylistsTab();
    return _buildQueueTab();
  }

  Future<void> _openArtistDetail(FollowedArtist artist) async {
    HapticFeedback.selectionClick();
    setState(() {
      _selectedArtist = artist;
      _selectedArtistProfile = null;
      _artistProfileTab = 0;
      _loadingArtistDetail = true;
    });
    try {
      final profile = await _c.getArtistProfile(artist);
      if (!mounted || _selectedArtist?.artistId != artist.artistId) return;
      setState(() {
        _selectedArtistProfile = profile;
      });
    } catch (e) {
      if (!mounted || _selectedArtist?.artistId != artist.artistId) return;
      _showSnack('Sanatçı profili yüklenemedi: $e');
    } finally {
      if (mounted && _selectedArtist?.artistId == artist.artistId) {
        setState(() {
          _loadingArtistDetail = false;
        });
      }
    }
  }

  List<Track> _playableTracks(List<Track> tracks) {
    final seen = <String>{};
    final playable = <Track>[];
    for (final track in tracks) {
      final vid = track.videoId.trim();
      if (vid.isEmpty || _c.isTrackBlocked(track)) continue;
      if (seen.add(vid)) {
        playable.add(track);
      }
    }
    return playable;
  }

  Future<void> _shuffleAndPlayTracks(
    List<Track> tracks, {
    String? label,
  }) async {
    final playable = _playableTracks(tracks);
    final trimmedLabel = label?.trim();
    if (playable.isEmpty) {
      _showSnack(
        (trimmedLabel != null && trimmedLabel.isNotEmpty)
            ? '$trimmedLabel için karıştırılacak şarkı bulunamadı'
            : 'Karıştırılacak şarkı bulunamadı',
      );
      return;
    }
    HapticFeedback.selectionClick();
    final playedCount = await _c.playShuffled(
      playable,
      label: trimmedLabel,
    );
    if (!mounted) return;
    if (playedCount <= 0) {
      _showSnack(
        (trimmedLabel != null && trimmedLabel.isNotEmpty)
            ? '$trimmedLabel için karıştırılacak şarkı bulunamadı'
            : 'Karıştırılacak şarkı bulunamadı',
      );
      return;
    }
    _showSnack(
      (trimmedLabel != null && trimmedLabel.isNotEmpty)
          ? '$trimmedLabel — $playedCount şarkı karıştırılarak çalınıyor'
          : '$playedCount şarkı karıştırılarak çalınıyor',
    );
  }

  void _shuffleQueueWithFeedback() {
    HapticFeedback.selectionClick();
    final shuffledCount = _c.shuffleQueue();
    if (!mounted) return;
    if (shuffledCount <= 0) {
      _showSnack('Karıştırılacak başka şarkı yok');
      return;
    }
    _showSnack(
      _c.currentTrack != null
          ? 'Sıradaki $shuffledCount şarkı karıştırıldı'
          : '$shuffledCount şarkı karıştırıldı',
    );
  }

  Widget _buildInlineShuffleButton({
    Key? key,
    required VoidCallback? onTap,
    String label = 'Karıştır',
  }) {
    final enabled = onTap != null;
    final color = enabled ? TerminalTheme.accent : TerminalTheme.textMuted;
    return InkWell(
      key: key,
      borderRadius: BorderRadius.circular(TerminalTheme.radiusPill),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.shuffle_rounded, size: 14, color: color),
            const SizedBox(width: 4),
            Text(
              label,
              style: TextStyle(
                color: color,
                fontSize: 12,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }

  List<Track> _activeProfileTracks() {
    final p = _selectedArtistProfile;
    if (p == null) return const [];
    final raw = _artistProfileTab == 0
        ? (p.latestTracks.isNotEmpty ? p.latestTracks : p.popularTracks)
        : _artistProfileTab == 1
            ? p.popularTracks
            : p.allTracks;
    return _playableTracks(raw);
  }

  List<Track> _allArtistProfileTracks() {
    final p = _selectedArtistProfile;
    if (p == null) return const [];
    return _playableTracks([
      ...p.allTracks,
      ...p.popularTracks,
      ...p.latestTracks,
    ]);
  }

  Future<void> _shuffleAndPlayArtist(FollowedArtist artist) async {
    final allTracks = _allArtistProfileTracks();
    if (allTracks.isEmpty) {
      _showSnack('${artist.name} için karıştırılacak şarkı bulunamadı');
      return;
    }
    HapticFeedback.selectionClick();
    final playedCount = await _c.playArtistShuffled(
      allTracks,
      artistName: artist.name,
    );
    if (!mounted) return;
    if (playedCount <= 0) {
      _showSnack('${artist.name} için karıştırılacak şarkı bulunamadı');
      return;
    }
    _showSnack(
      '${artist.name} — $playedCount şarkı karıştırılarak çalınıyor',
    );
  }

  Widget _buildArtistProfileView() {
    final artist = _selectedArtist!;
    final followed = _c.isFollowingArtist(artist.artistId, artist.name);
    final tracks = _activeProfileTracks();
    final allArtistTracks = _allArtistProfileTracks();

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(8, 8, 12, 6),
          child: Row(
            children: [
              IconButton(
                onPressed: () => setState(() => _selectedArtist = null),
                icon: const Icon(
                  Icons.arrow_back_rounded,
                  color: TerminalTheme.textPrimary,
                ),
              ),
              Expanded(
                child: Text(
                  artist.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: TerminalTheme.textPrimary,
                    fontWeight: FontWeight.w700,
                    fontSize: 17,
                  ),
                ),
              ),
              _PillChip(
                label: followed ? 'Takipte' : '+ Takip Et',
                active: !followed,
                onTap: () async {
                  HapticFeedback.selectionClick();
                  if (followed) {
                    await _c.unfollowArtist(artist.artistId);
                  } else {
                    await _c.followArtist(artist);
                  }
                },
              ),
              const SizedBox(width: 4),
              IconButton(
                visualDensity: VisualDensity.compact,
                tooltip: 'Sanatçıyı Engelle',
                onPressed: () => _confirmAndBlockArtist(
                  artistId: artist.artistId,
                  artistName: artist.name,
                  closeProfileOnBlock: true,
                ),
                icon: const Icon(
                  Icons.block_rounded,
                  size: 20,
                  color: TerminalTheme.danger,
                ),
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
          child: Row(
            children: [
              ElevatedButton.icon(
                key: const Key('artist_play_btn'),
                style: ElevatedButton.styleFrom(
                  backgroundColor: TerminalTheme.accent,
                  foregroundColor: TerminalTheme.bg,
                  disabledBackgroundColor: TerminalTheme.surfaceMuted,
                  disabledForegroundColor: TerminalTheme.textMuted,
                  elevation: 0,
                  shape: const StadiumBorder(),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 8,
                  ),
                  minimumSize: const Size(0, 36),
                ),
                onPressed: tracks.isEmpty
                    ? null
                    : () {
                        HapticFeedback.selectionClick();
                        _c.playTrack(tracks.first, fromList: tracks);
                      },
                icon: const Icon(Icons.play_arrow_rounded, size: 18),
                label: const Text(
                  'Çal',
                  style: TextStyle(fontWeight: FontWeight.w700),
                ),
              ),
              const SizedBox(width: 8),
              OutlinedButton.icon(
                key: const Key('artist_shuffle_btn'),
                style: OutlinedButton.styleFrom(
                  backgroundColor: TerminalTheme.surfaceElevated,
                  foregroundColor: TerminalTheme.accent,
                  disabledForegroundColor: TerminalTheme.textMuted,
                  side: BorderSide(
                    color: allArtistTracks.isEmpty
                        ? TerminalTheme.border
                        : TerminalTheme.accent.withValues(alpha: 0.55),
                  ),
                  shape: const StadiumBorder(),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 8,
                  ),
                  minimumSize: const Size(0, 36),
                ),
                onPressed: allArtistTracks.isEmpty
                    ? null
                    : () => unawaited(_shuffleAndPlayArtist(artist)),
                icon: const Icon(Icons.shuffle_rounded, size: 17),
                label: const Text(
                  'Karıştır',
                  style: TextStyle(fontWeight: FontWeight.w700),
                ),
              ),
              if (allArtistTracks.isNotEmpty) ...[
                const SizedBox(width: 10),
                Flexible(
                  child: Text(
                    '${allArtistTracks.length} şarkı',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontFamily: TerminalTheme.monoFont,
                      color: TerminalTheme.textMuted,
                      fontSize: 11,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
          child: Row(
            children: [
              Expanded(
                child: _SegmentButton(
                  label: 'Son Şarkılar',
                  active: _artistProfileTab == 0,
                  onTap: () => setState(() => _artistProfileTab = 0),
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: _SegmentButton(
                  label: 'Popüler',
                  active: _artistProfileTab == 1,
                  onTap: () => setState(() => _artistProfileTab = 1),
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: _SegmentButton(
                  label: 'Tümü',
                  active: _artistProfileTab == 2,
                  onTap: () => setState(() => _artistProfileTab = 2),
                ),
              ),
            ],
          ),
        ),
        Expanded(
          child: _loadingArtistDetail
              ? const _LoadingState(label: 'Sanatçı profili yükleniyor...')
              : tracks.isEmpty
                  ? const _EmptyState(
                      icon: Icons.music_off_rounded,
                      title: 'Şarkı bulunamadı',
                      subtitle: 'Bu bölümde listelenecek şarkı yok.',
                    )
                  : _buildTrackListView(tracks),
        ),
      ],
    );
  }

  Widget _buildArtistsTab() {
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 10, 12, 8),
          child: Row(
            children: [
              Expanded(
                child: _SegmentButton(
                  label: 'Son',
                  active: _artistsSubTab == 0,
                  onTap: () {
                    HapticFeedback.selectionClick();
                    setState(() => _artistsSubTab = 0);
                    if (_c.followedLatestTracks.isEmpty &&
                        _c.followedArtists.isNotEmpty) {
                      _c.loadFollowedLatestTracks();
                    }
                  },
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: _SegmentButton(
                  label: 'Takip (${_c.followedArtists.length})',
                  active: _artistsSubTab == 1,
                  onTap: () {
                    HapticFeedback.selectionClick();
                    setState(() => _artistsSubTab = 1);
                  },
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: _SegmentButton(
                  label: 'Engelli (${_c.blockedArtists.length})',
                  active: _artistsSubTab == 2,
                  onTap: () {
                    HapticFeedback.selectionClick();
                    setState(() => _artistsSubTab = 2);
                  },
                ),
              ),
              if (_artistsSubTab == 0) ...[
                const SizedBox(width: 4),
                IconButton(
                  visualDensity: VisualDensity.compact,
                  tooltip: 'Yenile',
                  onPressed: _c.loadFollowedLatestTracks,
                  icon: const Icon(
                    Icons.refresh_rounded,
                    color: TerminalTheme.accent,
                    size: 20,
                  ),
                ),
              ],
            ],
          ),
        ),
        if (_artistsSubTab == 0)
          Expanded(
            child: _c.followedArtists.isEmpty
                ? _EmptyState(
                    icon: Icons.people_outline_rounded,
                    title: 'Henüz takip ettiğiniz sanatçı yok',
                    subtitle:
                        'Takip ettiğiniz sanatçıların en son şarkıları burada listelenir.',
                    actionLabel: 'Sanatçı Ara ve Takip Et',
                    onAction: () => setState(() => _artistsSubTab = 1),
                  )
                : _c.isLoadingArtists && _c.followedLatestTracks.isEmpty
                    ? const _LoadingState(label: 'Son şarkılar getiriliyor...')
                    : RefreshIndicator(
                        color: TerminalTheme.accent,
                        backgroundColor: TerminalTheme.surfaceElevated,
                        onRefresh: _c.loadFollowedLatestTracks,
                        child: _c.followedLatestTracks.isEmpty
                            ? ListView(
                                physics: const AlwaysScrollableScrollPhysics(),
                                children: const [
                                  SizedBox(height: 80),
                                  _EmptyState(
                                    icon: Icons.refresh_rounded,
                                    title: 'Henüz şarkı yüklenmedi',
                                    subtitle:
                                        'Aşağı çekin veya yenile butonuna dokunun.',
                                  ),
                                ],
                              )
                            : () {
                                final latestTracks =
                                    _playableTracks(_c.followedLatestTracks);
                                return Column(
                                  children: [
                                    Padding(
                                      padding: const EdgeInsets.fromLTRB(
                                        16,
                                        2,
                                        16,
                                        6,
                                      ),
                                      child: Row(
                                        children: [
                                          Expanded(
                                            child: Text(
                                              'SON ŞARKILAR (${latestTracks.length})',
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: const TextStyle(
                                                fontFamily:
                                                    TerminalTheme.monoFont,
                                                color: TerminalTheme.textMuted,
                                                fontSize: 11,
                                                fontWeight: FontWeight.w600,
                                                letterSpacing: 0.5,
                                              ),
                                            ),
                                          ),
                                          if (latestTracks.isNotEmpty) ...[
                                            const SizedBox(width: 8),
                                            _buildInlineShuffleButton(
                                              key: const Key(
                                                'followed_latest_shuffle_btn',
                                              ),
                                              onTap: () => unawaited(
                                                _shuffleAndPlayTracks(
                                                  latestTracks,
                                                  label: 'Takip edilenler',
                                                ),
                                              ),
                                            ),
                                          ],
                                        ],
                                      ),
                                    ),
                                    Expanded(
                                      child: _buildTrackListView(latestTracks),
                                    ),
                                  ],
                                );
                              }(),
                      ),
          )
        else if (_artistsSubTab == 2)
          Expanded(
            child: _c.blockedArtists.isEmpty
                ? const _EmptyState(
                    icon: Icons.block_rounded,
                    title: 'Engellenen sanatçı yok',
                    subtitle:
                        'İstemediğiniz sanatçıları şarkı menüsünden (+) veya sanatçı profilinden engelleyebilirsiniz.',
                  )
                : ListView.separated(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 4,
                    ),
                    itemCount: _c.blockedArtists.length,
                    separatorBuilder: (_, __) => const SizedBox(height: 8),
                    itemBuilder: (ctx, idx) {
                      final b = _c.blockedArtists[idx];
                      return Container(
                        padding: const EdgeInsets.fromLTRB(12, 10, 10, 10),
                        decoration: BoxDecoration(
                          color: TerminalTheme.surface,
                          borderRadius: BorderRadius.circular(
                            TerminalTheme.radiusMd,
                          ),
                          border: Border.all(color: TerminalTheme.border),
                        ),
                        child: Row(
                          children: [
                            Container(
                              width: 36,
                              height: 36,
                              alignment: Alignment.center,
                              decoration: BoxDecoration(
                                color: TerminalTheme.danger.withValues(
                                  alpha: 0.14,
                                ),
                                borderRadius: BorderRadius.circular(
                                  TerminalTheme.radiusPill,
                                ),
                              ),
                              child: const Icon(
                                Icons.block_rounded,
                                color: TerminalTheme.danger,
                                size: 18,
                              ),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Text(
                                b.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: TerminalTheme.textPrimary,
                                  fontWeight: FontWeight.w600,
                                  fontSize: 14.5,
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            OutlinedButton(
                              style: OutlinedButton.styleFrom(
                                foregroundColor: TerminalTheme.accent,
                                side: const BorderSide(
                                  color: TerminalTheme.border,
                                ),
                                shape: const StadiumBorder(),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                  vertical: 6,
                                ),
                              ),
                              onPressed: () {
                                HapticFeedback.selectionClick();
                                _c.unblockArtist(b);
                                _showSnack('${b.name} engeli kaldırıldı');
                              },
                              child: const Text(
                                'Engeli Kaldır',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          ],
                        ),
                      );
                    },
                  ),
          )
        else
          Expanded(
            child: Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 2, 16, 10),
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 14),
                    decoration: BoxDecoration(
                      color: TerminalTheme.surface,
                      borderRadius: BorderRadius.circular(
                        TerminalTheme.radiusPill,
                      ),
                      border: Border.all(color: TerminalTheme.border),
                    ),
                    child: Row(
                      children: [
                        const Icon(
                          Icons.person_search_rounded,
                          size: 19,
                          color: TerminalTheme.accent,
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: TextField(
                            controller: _artistSearchController,
                            style: const TextStyle(
                              color: TerminalTheme.textPrimary,
                              fontSize: 14.5,
                            ),
                            cursorColor: TerminalTheme.accent,
                            textInputAction: TextInputAction.search,
                            onChanged: (_) => setState(() {}),
                            onSubmitted: (q) => _c.searchArtists(q),
                            decoration: const InputDecoration(
                              isDense: true,
                              border: InputBorder.none,
                              hintText: 'Sanatçı ara ve takip et...',
                              hintStyle: TextStyle(
                                color: TerminalTheme.textMuted,
                                fontSize: 14,
                              ),
                              contentPadding: EdgeInsets.symmetric(
                                vertical: 12,
                              ),
                            ),
                          ),
                        ),
                        if (_artistSearchController.text.isNotEmpty)
                          IconButton(
                            visualDensity: VisualDensity.compact,
                            onPressed: () {
                              _artistSearchController.clear();
                              _c.searchArtists('');
                              setState(() {});
                            },
                            icon: const Icon(
                              Icons.close_rounded,
                              size: 18,
                              color: TerminalTheme.textMuted,
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
                Expanded(
                  child: _artistSearchController.text.trim().isNotEmpty
                      ? (_c.isLoadingArtists && _c.artistSearchResults.isEmpty
                          ? const _LoadingState(label: 'Sanatçı aranıyor...')
                          : ListView.separated(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 16,
                                vertical: 4,
                              ),
                              itemCount: _c.artistSearchResults.length,
                              separatorBuilder: (_, __) =>
                                  const SizedBox(height: 8),
                              itemBuilder: (ctx, idx) {
                                final a = _c.artistSearchResults[idx];
                                final followed = _c.isFollowingArtist(
                                  a.artistId,
                                  a.name,
                                );
                                return _ArtistTile(
                                  name: a.name,
                                  followed: followed,
                                  onTap: () => _openArtistDetail(a),
                                  onLongPress: () => _showArtistActions(a),
                                  onToggleFollow: () async {
                                    HapticFeedback.selectionClick();
                                    if (followed) {
                                      await _c.unfollowArtist(a.artistId);
                                    } else {
                                      await _c.followArtist(a);
                                    }
                                  },
                                  onBlock: () => _confirmAndBlockArtist(
                                    artistId: a.artistId,
                                    artistName: a.name,
                                  ),
                                );
                              },
                            ))
                      : _c.followedArtists.isEmpty
                          ? const _EmptyState(
                              icon: Icons.person_search_rounded,
                              title: 'Sanatçı keşfet',
                              subtitle:
                                  'Yukarıdan sanatçı arayıp tek dokunuşla takip edebilirsiniz.',
                            )
                          : ListView.separated(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 16,
                                vertical: 4,
                              ),
                              itemCount: _c.followedArtists.length,
                              separatorBuilder: (_, __) =>
                                  const SizedBox(height: 8),
                              itemBuilder: (ctx, idx) {
                                final a = _c.followedArtists[idx];
                                return _ArtistTile(
                                  name: a.name,
                                  followed: true,
                                  onTap: () => _openArtistDetail(a),
                                  onLongPress: () => _showArtistActions(a),
                                  onToggleFollow: () {
                                    HapticFeedback.selectionClick();
                                    _c.unfollowArtist(a.artistId);
                                  },
                                  onBlock: () => _confirmAndBlockArtist(
                                    artistId: a.artistId,
                                    artistName: a.name,
                                  ),
                                );
                              },
                            ),
                ),
              ],
            ),
          ),
      ],
    );
  }

  List<Track> _currentDiscoverTracks() {
    if (_showingSearch) return _c.searchResults;
    if (_discoverFilter == 2 && _c.history.isNotEmpty) return _c.history;
    if (_discoverFilter == 3) return _c.favorites;
    if (_discoverFilter == 1) return _c.recommendations;
    return _c.discoverTrending.isNotEmpty
        ? _c.discoverTrending
        : _c.recommendations;
  }

  Widget _buildDiscoverTab() {
    final activeFilter =
        (_discoverFilter == 2 && _c.history.isEmpty) ? 0 : _discoverFilter;
    final searchFocused = _searchFocusNode.hasFocus;

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 8),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 160),
            padding: const EdgeInsets.symmetric(horizontal: 14),
            decoration: BoxDecoration(
              color: TerminalTheme.surface,
              borderRadius: BorderRadius.circular(TerminalTheme.radiusPill),
              border: Border.all(
                color: searchFocused
                    ? TerminalTheme.accent
                    : TerminalTheme.border,
                width: searchFocused ? 1.2 : 1,
              ),
            ),
            child: Row(
              children: [
                Icon(
                  Icons.search_rounded,
                  size: 20,
                  color: searchFocused
                      ? TerminalTheme.accent
                      : TerminalTheme.textMuted,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: TextField(
                    controller: _searchController,
                    focusNode: _searchFocusNode,
                    style: const TextStyle(
                      color: TerminalTheme.textPrimary,
                      fontSize: 14.5,
                    ),
                    cursorColor: TerminalTheme.accent,
                    textInputAction: TextInputAction.search,
                    onChanged: (_) => setState(() {}),
                    onSubmitted: (_) => _runSearch(),
                    decoration: const InputDecoration(
                      isDense: true,
                      border: InputBorder.none,
                      hintText: 'Şarkı, sanatçı veya YouTube linki...',
                      hintStyle: TextStyle(
                        color: TerminalTheme.textMuted,
                        fontSize: 14,
                      ),
                      contentPadding: EdgeInsets.symmetric(vertical: 12),
                    ),
                  ),
                ),
                if (_searchController.text.isNotEmpty || _showingSearch)
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    icon: const Icon(
                      Icons.close_rounded,
                      size: 18,
                      color: TerminalTheme.textSecondary,
                    ),
                    onPressed: _clearSearch,
                  ),
              ],
            ),
          ),
        ),
        if (!_showingSearch)
          SizedBox(
            height: 40,
            child: ListView(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              scrollDirection: Axis.horizontal,
              children: [
                _PillChip(
                  label: 'Keşfet',
                  active: activeFilter == 0,
                  onTap: () {
                    HapticFeedback.selectionClick();
                    setState(() => _discoverFilter = 0);
                    if (_c.discoverTrending.isEmpty &&
                        _c.discoverNewReleases.isEmpty) {
                      _c.loadDiscoverFeed();
                    }
                  },
                ),
                const SizedBox(width: 8),
                _PillChip(
                  label: 'Önerilenler',
                  active: activeFilter == 1,
                  onTap: () {
                    HapticFeedback.selectionClick();
                    setState(() => _discoverFilter = 1);
                  },
                ),
                if (_c.history.isNotEmpty) ...[
                  const SizedBox(width: 8),
                  _PillChip(
                    label: 'Son Dinlenenler',
                    active: activeFilter == 2,
                    onTap: () {
                      HapticFeedback.selectionClick();
                      setState(() => _discoverFilter = 2);
                    },
                  ),
                ],
                const SizedBox(width: 8),
                _PillChip(
                  label: _c.favorites.isEmpty
                      ? 'Favoriler'
                      : 'Favoriler (${_c.favorites.length})',
                  active: activeFilter == 3,
                  onTap: () {
                    HapticFeedback.selectionClick();
                    setState(() => _discoverFilter = 3);
                  },
                ),
              ],
            ),
          ),
        if (!_showingSearch && activeFilter == 0)
          Expanded(child: _buildDiscoverFeedView())
        else ...[
          if (_showingSearch && _c.searchArtistsResults.isNotEmpty) ...[
            const Padding(
              padding: EdgeInsets.fromLTRB(16, 2, 16, 6),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  'SANATÇILAR',
                  style: TextStyle(
                    fontFamily: TerminalTheme.monoFont,
                    color: TerminalTheme.textMuted,
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    letterSpacing: 0.5,
                  ),
                ),
              ),
            ),
            SizedBox(
              height: 54,
              child: ListView.separated(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                scrollDirection: Axis.horizontal,
                itemCount: _c.searchArtistsResults.length,
                separatorBuilder: (_, __) => const SizedBox(width: 8),
                itemBuilder: (ctx, i) {
                  final a = _c.searchArtistsResults[i];
                  final initial = a.name.isNotEmpty
                      ? a.name.characters.first.toUpperCase()
                      : '?';
                  return InkWell(
                    borderRadius: BorderRadius.circular(TerminalTheme.radiusLg),
                    onTap: () => _openArtistDetail(a),
                    onLongPress: () => _showArtistActions(a),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 8,
                      ),
                      decoration: BoxDecoration(
                        color: TerminalTheme.surface,
                        borderRadius: BorderRadius.circular(
                          TerminalTheme.radiusLg,
                        ),
                        border: Border.all(color: TerminalTheme.border),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          CircleAvatar(
                            radius: 15,
                            backgroundColor: TerminalTheme.accentDim,
                            child: Text(
                              initial,
                              style: const TextStyle(
                                color: TerminalTheme.accent,
                                fontWeight: FontWeight.w700,
                                fontSize: 13,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Text(
                            a.name,
                            style: const TextStyle(
                              color: TerminalTheme.textPrimary,
                              fontWeight: FontWeight.w600,
                              fontSize: 13.5,
                            ),
                          ),
                          const SizedBox(width: 4),
                          const Icon(
                            Icons.chevron_right_rounded,
                            size: 16,
                            color: TerminalTheme.textMuted,
                          ),
                        ],
                      ),
                    ),
                  );
                },
              ),
            ),
            const SizedBox(height: 6),
          ],
          () {
            final currentTracks = _playableTracks(_currentDiscoverTracks());
            final baseHeader = _showingSearch
                ? 'ARAMA SONUÇLARI'
                : activeFilter == 2
                    ? 'SON DİNLENENLER'
                    : activeFilter == 3
                        ? 'FAVORİLERİM'
                        : 'ÖNERİLENLER';
            final headerLabel = currentTracks.isEmpty
                ? baseHeader
                : '$baseHeader (${currentTracks.length})';
            final shuffleLabel = _showingSearch
                ? 'Arama sonuçları'
                : activeFilter == 2
                    ? 'Son dinlenenler'
                    : activeFilter == 3
                        ? 'Favoriler'
                        : 'Önerilenler';
            return Padding(
              padding: const EdgeInsets.fromLTRB(16, 6, 16, 4),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      headerLabel,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontFamily: TerminalTheme.monoFont,
                        color: TerminalTheme.textMuted,
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        letterSpacing: 0.5,
                      ),
                    ),
                  ),
                  if (currentTracks.isNotEmpty) ...[
                    const SizedBox(width: 8),
                    _buildInlineShuffleButton(
                      key: Key(
                        _showingSearch
                            ? 'search_shuffle_btn'
                            : 'discover_filter_shuffle_btn',
                      ),
                      onTap: () => unawaited(
                        _shuffleAndPlayTracks(
                          currentTracks,
                          label: shuffleLabel,
                        ),
                      ),
                    ),
                  ],
                  if (!_showingSearch && activeFilter == 1) ...[
                    const SizedBox(width: 6),
                    InkWell(
                      borderRadius:
                          BorderRadius.circular(TerminalTheme.radiusPill),
                      onTap: () {
                        HapticFeedback.selectionClick();
                        _c.loadRecommendations();
                      },
                      child: const Padding(
                        padding:
                            EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                        child: Text(
                          'Yenile',
                          style: TextStyle(
                            color: TerminalTheme.accent,
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            );
          }(),
          Expanded(
            child: _c.isLoadingList && _currentDiscoverTracks().isEmpty
                ? const _LoadingState(label: 'Müzikler yükleniyor...')
                : RefreshIndicator(
                    color: TerminalTheme.accent,
                    backgroundColor: TerminalTheme.surfaceElevated,
                    onRefresh: () async {
                      if (_showingSearch &&
                          _searchController.text.trim().isNotEmpty) {
                        await _c.search(_searchController.text.trim());
                      } else if (activeFilter == 1) {
                        await _c.loadRecommendations();
                      } else {
                        await _c.refreshLibrary();
                      }
                    },
                    child: _currentDiscoverTracks().isEmpty
                        ? ListView(
                            physics: const AlwaysScrollableScrollPhysics(),
                            children: [
                              const SizedBox(height: 64),
                              _EmptyState(
                                icon: _showingSearch
                                    ? Icons.search_off_rounded
                                    : activeFilter == 3
                                        ? Icons.star_outline_rounded
                                        : Icons.explore_outlined,
                                title: _showingSearch
                                    ? 'Sonuç bulunamadı'
                                    : activeFilter == 3
                                        ? 'Henüz favori şarkınız yok'
                                        : 'Henüz öneri yok',
                                subtitle: _showingSearch
                                    ? 'Farklı bir şarkı veya sanatçı adı deneyin.'
                                    : activeFilter == 3
                                        ? 'Beğendiğiniz şarkıları yıldız ikonuna basarak kaydedin.'
                                        : 'Aşağı çekip yenileyin veya yukarıdan arama yapın.',
                              ),
                            ],
                          )
                        : _buildTrackListView(_currentDiscoverTracks()),
                  ),
          ),
        ],
      ],
    );
  }

  Widget _buildDiscoverFeedView() {
    final activeGenre = _c.activeDiscoverGenre;
    final artists = _c.discoverArtists;
    final fresh = _c.discoverNewReleases;
    final trending = _c.discoverTrending.isNotEmpty
        ? _c.discoverTrending
        : _c.recommendations;
    final isLoading =
        _c.isLoadingDiscover && artists.isEmpty && fresh.isEmpty && trending.isEmpty;

    return RefreshIndicator(
      color: TerminalTheme.accent,
      backgroundColor: TerminalTheme.surfaceElevated,
      onRefresh: () =>
          _c.loadDiscoverFeed(genre: activeGenre, forceRefresh: true),
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(0, 8, 0, 16),
        children: [
          // Genre / mood selector strip
          SizedBox(
            height: 36,
            child: ListView.separated(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              scrollDirection: Axis.horizontal,
              itemCount: YtmClient.discoverGenres.length,
              separatorBuilder: (_, __) => const SizedBox(width: 6),
              itemBuilder: (ctx, i) {
                final g = YtmClient.discoverGenres[i];
                final selected = g == activeGenre;
                return InkWell(
                  borderRadius: BorderRadius.circular(TerminalTheme.radiusPill),
                  onTap: () {
                    HapticFeedback.selectionClick();
                    _c.loadDiscoverFeed(genre: g, forceRefresh: true);
                  },
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 7,
                    ),
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: selected
                          ? TerminalTheme.accentDim
                          : TerminalTheme.surface,
                      borderRadius: BorderRadius.circular(
                        TerminalTheme.radiusPill,
                      ),
                      border: Border.all(
                        color: selected
                            ? TerminalTheme.accent.withValues(alpha: 0.7)
                            : TerminalTheme.border,
                      ),
                    ),
                    child: Text(
                      g,
                      style: TextStyle(
                        color: selected
                            ? TerminalTheme.accent
                            : TerminalTheme.textSecondary,
                        fontSize: 12,
                        fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
          const SizedBox(height: 12),

          if (isLoading)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 48),
              child: _LoadingState(
                label: 'Yeni şarkılar ve sanatçılar keşfediliyor...',
              ),
            )
          else if (_c.isLoadingDiscover)
            const Padding(
              padding: EdgeInsets.fromLTRB(16, 0, 16, 10),
              child: LinearProgressIndicator(
                minHeight: 2,
                color: TerminalTheme.accent,
                backgroundColor: TerminalTheme.surfaceMuted,
              ),
            ),

          if (!isLoading && artists.isNotEmpty) ...[
            _buildDiscoverSectionHeader(
              title: activeGenre == 'Tümü'
                  ? 'POPÜLER & YENİ SANATÇILAR'
                  : '$activeGenre • SANATÇILAR',
              actionLabel: 'Yenile',
              onAction: () =>
                  _c.loadDiscoverFeed(genre: activeGenre, forceRefresh: true),
            ),
            const SizedBox(height: 8),
            SizedBox(
              height: 112,
              child: ListView.separated(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                scrollDirection: Axis.horizontal,
                itemCount: artists.length,
                separatorBuilder: (_, __) => const SizedBox(width: 10),
                itemBuilder: (ctx, i) {
                  final artist = artists[i];
                  final followed = _c.isFollowingArtist(
                    artist.artistId,
                    artist.name,
                  );
                  return _HoverArtistCard(
                    artist: artist,
                    followed: followed,
                    onTap: () => _openArtistDetail(artist.toFollowedArtist()),
                    onLongPress: () =>
                        _showArtistActions(artist.toFollowedArtist()),
                    onToggleFollow: () async {
                      HapticFeedback.selectionClick();
                      if (followed) {
                        await _c.unfollowArtist(artist.artistId);
                      } else {
                        await _c.followArtist(artist.toFollowedArtist());
                        _showSnack('${artist.name} takip edildi');
                      }
                    },
                    onShowActions: () =>
                        _showArtistActions(artist.toFollowedArtist()),
                  );
                },
              ),
            ),
            const SizedBox(height: 16),
          ],

          if (!isLoading && fresh.isNotEmpty) ...[
            _buildDiscoverSectionHeader(
              title: 'YENİ ÇIKANLAR',
              badge: 'YENİ',
              secondaryActionKey: const Key('discover_new_shuffle_btn'),
              secondaryActionIcon: Icons.shuffle_rounded,
              secondaryActionLabel: 'Karıştır',
              onSecondaryAction: () => unawaited(
                _shuffleAndPlayTracks(fresh, label: 'Yeni çıkanlar'),
              ),
              actionLabel: 'Çal',
              onAction: () {
                final playableFresh = _playableTracks(fresh);
                if (playableFresh.isEmpty) return;
                HapticFeedback.selectionClick();
                _c.playTrack(playableFresh.first, fromList: playableFresh);
              },
            ),
            const SizedBox(height: 8),
            for (var i = 0; i < fresh.length; i++)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                child: _buildTrackCard(
                  fresh[i],
                  index: i,
                  fromList: fresh,
                  tagLabel: 'YENİ',
                ),
              ),
            const SizedBox(height: 8),
          ],

          if (!isLoading && trending.isNotEmpty) ...[
            _buildDiscoverSectionHeader(
              title: activeGenre == 'Tümü'
                  ? 'TRENDLER & HİT ŞARKILAR'
                  : '${activeGenre.toUpperCase()} • ÖNE ÇIKANLAR',
              secondaryActionKey: const Key('discover_trend_shuffle_btn'),
              secondaryActionIcon: Icons.shuffle_rounded,
              secondaryActionLabel: 'Karıştır',
              onSecondaryAction: () => unawaited(
                _shuffleAndPlayTracks(
                  trending,
                  label: activeGenre == 'Tümü' ? 'Trendler' : activeGenre,
                ),
              ),
              actionLabel: 'Çal',
              onAction: () {
                final playableTrending = _playableTracks(trending);
                if (playableTrending.isEmpty) return;
                HapticFeedback.selectionClick();
                _c.playTrack(
                  playableTrending.first,
                  fromList: playableTrending,
                );
              },
            ),
            const SizedBox(height: 8),
            for (var i = 0; i < trending.length; i++)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                child: _buildTrackCard(
                  trending[i],
                  index: i,
                  fromList: trending,
                ),
              ),
          ],

          if (!isLoading &&
              artists.isEmpty &&
              fresh.isEmpty &&
              trending.isEmpty)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 48),
              child: _EmptyState(
                icon: Icons.explore_outlined,
                title: 'Keşfet akışı yüklenemedi',
                subtitle: 'Aşağı çekip yenileyin veya yukarıdan arama yapın.',
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildDiscoverSectionHeader({
    required String title,
    String? badge,
    Key? secondaryActionKey,
    IconData? secondaryActionIcon,
    String? secondaryActionLabel,
    VoidCallback? onSecondaryAction,
    String? actionLabel,
    VoidCallback? onAction,
  }) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Row(
        children: [
          if (badge != null) ...[
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              decoration: BoxDecoration(
                color: TerminalTheme.accentDim,
                borderRadius: BorderRadius.circular(4),
                border: Border.all(
                  color: TerminalTheme.accent.withValues(alpha: 0.45),
                ),
              ),
              child: Text(
                badge,
                style: const TextStyle(
                  fontFamily: TerminalTheme.monoFont,
                  color: TerminalTheme.accent,
                  fontSize: 9.5,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            const SizedBox(width: 8),
          ],
          Expanded(
            child: Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontFamily: TerminalTheme.monoFont,
                color: TerminalTheme.textMuted,
                fontSize: 11,
                fontWeight: FontWeight.w600,
                letterSpacing: 0.5,
              ),
            ),
          ),
          if (secondaryActionLabel != null && onSecondaryAction != null) ...[
            const SizedBox(width: 6),
            InkWell(
              key: secondaryActionKey,
              borderRadius: BorderRadius.circular(TerminalTheme.radiusPill),
              onTap: onSecondaryAction,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (secondaryActionIcon != null) ...[
                      Icon(
                        secondaryActionIcon,
                        size: 13,
                        color: TerminalTheme.accent,
                      ),
                      const SizedBox(width: 3),
                    ],
                    Text(
                      secondaryActionLabel,
                      style: const TextStyle(
                        color: TerminalTheme.accent,
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
          if (actionLabel != null && onAction != null) ...[
            const SizedBox(width: 4),
            InkWell(
              borderRadius: BorderRadius.circular(TerminalTheme.radiusPill),
              onTap: onAction,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
                child: Text(
                  actionLabel,
                  style: const TextStyle(
                    color: TerminalTheme.accent,
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildPlaylistsTab() {
    if (_selectedPlaylist != null || _showingFavorites) {
      final title =
          _showingFavorites ? 'Favorilerim' : _selectedPlaylist!.name;
      final listTracks = _showingFavorites ? _c.favorites : _playlistTracks;
      final playableTracks = _playableTracks(listTracks);
      final playAllKey = _showingFavorites
          ? const Key('favorites_play_all_btn')
          : const Key('playlist_play_all_btn');
      final shuffleKey = _showingFavorites
          ? const Key('favorites_shuffle_btn')
          : const Key('playlist_shuffle_btn');

      return Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(8, 8, 16, 6),
            child: Row(
              children: [
                IconButton(
                  onPressed: _closePlaylistDetail,
                  icon: const Icon(
                    Icons.arrow_back_rounded,
                    color: TerminalTheme.textPrimary,
                  ),
                ),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: TerminalTheme.textPrimary,
                          fontWeight: FontWeight.w700,
                          fontSize: 17,
                        ),
                      ),
                      Text(
                        '${listTracks.length} şarkı',
                        style: const TextStyle(
                          fontFamily: TerminalTheme.monoFont,
                          color: TerminalTheme.textMuted,
                          fontSize: 11,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          if (listTracks.isNotEmpty)
            Align(
              alignment: Alignment.centerLeft,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
                child: Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    ElevatedButton.icon(
                      key: playAllKey,
                      style: ElevatedButton.styleFrom(
                        backgroundColor: TerminalTheme.accent,
                        foregroundColor: TerminalTheme.bg,
                        disabledBackgroundColor: TerminalTheme.surfaceMuted,
                        disabledForegroundColor: TerminalTheme.textMuted,
                        elevation: 0,
                        shape: const StadiumBorder(),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 8,
                        ),
                        minimumSize: const Size(0, 36),
                      ),
                      onPressed: playableTracks.isEmpty
                          ? null
                          : () {
                              HapticFeedback.selectionClick();
                              _c.playTrack(
                                playableTracks.first,
                                fromList: playableTracks,
                              );
                            },
                      icon: const Icon(Icons.play_arrow_rounded, size: 18),
                      label: const Text(
                        'Tümünü Çal',
                        style: TextStyle(fontWeight: FontWeight.w700),
                      ),
                    ),
                    OutlinedButton.icon(
                      key: shuffleKey,
                      style: OutlinedButton.styleFrom(
                        backgroundColor: TerminalTheme.surfaceElevated,
                        foregroundColor: TerminalTheme.accent,
                        disabledForegroundColor: TerminalTheme.textMuted,
                        side: BorderSide(
                          color: playableTracks.isEmpty
                              ? TerminalTheme.border
                              : TerminalTheme.accent.withValues(alpha: 0.55),
                        ),
                        shape: const StadiumBorder(),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 8,
                        ),
                        minimumSize: const Size(0, 36),
                      ),
                      onPressed: playableTracks.isEmpty
                          ? null
                          : () => unawaited(
                                _shuffleAndPlayTracks(
                                  playableTracks,
                                  label: title,
                                ),
                              ),
                      icon: const Icon(Icons.shuffle_rounded, size: 17),
                      label: const Text(
                        'Karıştır',
                        style: TextStyle(fontWeight: FontWeight.w700),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          Expanded(
            child: listTracks.isEmpty
                ? const _EmptyState(
                    icon: Icons.queue_music_rounded,
                    title: 'Bu listede henüz şarkı yok',
                    subtitle: 'Keşfet kısmından + butonuna basarak ekleyin.',
                  )
                : _buildTrackListView(
                    listTracks,
                    onRemoveFromPlaylist: _selectedPlaylist != null
                        ? (t) async {
                            await _c.removeTrackFromPlaylist(
                              _selectedPlaylist!.id,
                              t.videoId,
                            );
                            final refreshed = await _c.getPlaylistTracks(
                              _selectedPlaylist!.id,
                            );
                            if (mounted) {
                              setState(() => _playlistTracks = refreshed);
                            }
                          }
                        : null,
                  ),
          ),
        ],
      );
    }

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
      children: [
        ElevatedButton.icon(
          style: ElevatedButton.styleFrom(
            backgroundColor: TerminalTheme.accentDim,
            foregroundColor: TerminalTheme.accent,
            elevation: 0,
            side: BorderSide(
              color: TerminalTheme.accent.withValues(alpha: 0.45),
            ),
            padding: const EdgeInsets.symmetric(vertical: 14),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(TerminalTheme.radiusMd),
            ),
          ),
          onPressed: () => _showCreatePlaylistDialog(),
          icon: const Icon(Icons.add_rounded, size: 20),
          label: const Text(
            'Yeni Liste Oluştur',
            style: TextStyle(fontWeight: FontWeight.w700, fontSize: 14.5),
          ),
        ),
        const SizedBox(height: 14),
        _PlaylistTile(
          icon: Icons.star_rounded,
          title: 'Favorilerim',
          count: _c.favorites.length,
          onTap: _openFavorites,
        ),
        const SizedBox(height: 8),
        ..._c.playlists.map(
          (pl) => Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: _PlaylistTile(
              icon: Icons.queue_music_rounded,
              title: pl.name,
              count: pl.trackCount,
              onTap: () => _openPlaylist(pl),
              onDelete: () => _confirmDeletePlaylist(pl),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildQueueTab() {
    final tracks = _c.queue;
    if (tracks.isEmpty) {
      return const _EmptyState(
        icon: Icons.queue_music_rounded,
        title: 'Çalma sırası boş',
        subtitle: 'Keşfet sekmesinden bir şarkı seçerek hemen dinlemeye başlayın.',
      );
    }
    final activeIdx = _c.currentIndex;
    final hasActive = activeIdx >= 0 && activeIdx < tracks.length;
    final upcomingCount = hasActive ? tracks.length - activeIdx - 1 : 0;
    final headerText = hasActive && upcomingCount > 0
        ? 'SIRA (${tracks.length}) • SIRADA $upcomingCount'
        : 'SIRA (${tracks.length})';
    final canShuffle = _c.canShuffleQueue;

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 6),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  headerText,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontFamily: TerminalTheme.monoFont,
                    color: TerminalTheme.textMuted,
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    letterSpacing: 0.5,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              OutlinedButton.icon(
                key: const Key('queue_shuffle_btn'),
                style: OutlinedButton.styleFrom(
                  backgroundColor: TerminalTheme.surfaceElevated,
                  foregroundColor: TerminalTheme.accent,
                  disabledForegroundColor: TerminalTheme.textMuted,
                  side: BorderSide(
                    color: canShuffle
                        ? TerminalTheme.accent.withValues(alpha: 0.55)
                        : TerminalTheme.border,
                  ),
                  shape: const StadiumBorder(),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 6,
                  ),
                  minimumSize: const Size(0, 32),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                onPressed: canShuffle ? _shuffleQueueWithFeedback : null,
                icon: const Icon(Icons.shuffle_rounded, size: 15),
                label: const Text(
                  'Karıştır',
                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700),
                ),
              ),
            ],
          ),
        ),
        Expanded(child: _buildTrackListView(tracks, isQueue: true)),
      ],
    );
  }

  Widget _buildTrackListView(
    List<Track> tracks, {
    bool isQueue = false,
    Future<void> Function(Track)? onRemoveFromPlaylist,
  }) {
    return ListView.separated(
      physics: const AlwaysScrollableScrollPhysics(),
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
      itemCount: tracks.length,
      separatorBuilder: (_, __) => const SizedBox(height: 8),
      itemBuilder: (context, index) => RepaintBoundary(
        child: _buildTrackCard(
          tracks[index],
          index: index,
          fromList: tracks,
          isQueue: isQueue,
          onRemoveFromPlaylist: onRemoveFromPlaylist,
        ),
      ),
    );
  }

  Widget _buildTrackCard(
    Track track, {
    required int index,
    required List<Track> fromList,
    bool isQueue = false,
    String? tagLabel,
    Future<void> Function(Track)? onRemoveFromPlaylist,
  }) {
    final isCurrent = _c.currentTrack?.videoId == track.videoId;
    final isFav = _c.isFavorite(track.videoId);

    return _HoverTrackCard(
      track: track,
      index: index,
      isCurrent: isCurrent,
      isPlaying: _c.isPlaying,
      isFav: isFav,
      tagLabel: tagLabel,
      onTap: () {
        HapticFeedback.selectionClick();
        if (isQueue) {
          _c.playTrack(track);
        } else {
          _c.playTrack(track, fromList: fromList);
        }
      },
      onLongPress: () {
        HapticFeedback.mediumImpact();
        _showTrackActions(track);
      },
      onToggleFav: () {
        HapticFeedback.selectionClick();
        _c.toggleFavorite(track);
      },
      onMore: () => _showTrackActions(track),
      onRemove: onRemoveFromPlaylist != null
          ? () => onRemoveFromPlaylist(track)
          : null,
    );
  }

  Widget _buildMiniPlayer() {
    final track = _c.currentTrack;
    if (track == null) return const SizedBox.shrink();

    final hasPlaybackError = !_c.isBuffering &&
        _c.statusMessage != null &&
        _c.statusMessage!.startsWith('playback error:');

    return RepaintBoundary(
      child: Container(
        key: const Key('mini_player_card'),
        margin: const EdgeInsets.fromLTRB(12, 4, 12, 8),
        decoration: BoxDecoration(
          color: TerminalTheme.surfaceElevated,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
            color: hasPlaybackError
                ? TerminalTheme.danger.withValues(alpha: 0.6)
                : TerminalTheme.accent.withValues(alpha: 0.35),
          ),
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(13),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              _SponsorBlockSkipPill(
                pillKey: const Key('sponsorblock_skip_pill'),
                skipButtonKey: const Key('sponsorblock_skip_btn'),
                dismissButtonKey: const Key('sponsorblock_dismiss_btn'),
                controller: _c,
                compact: true,
              ),
              RepaintBoundary(
                child: SizedBox(
                  height: 2.5,
                  child: ValueListenableBuilder<Duration>(
                    valueListenable: _c.positionListenable,
                    builder: (context, pos, _) {
                      final totalMs = _c.duration.inMilliseconds;
                      final posMs =
                          pos.inMilliseconds.clamp(0, totalMs > 0 ? totalMs : 1);
                      final progress =
                          totalMs > 0 ? (posMs / totalMs).clamp(0.0, 1.0) : 0.0;
                      return LinearProgressIndicator(
                        value: _c.isBuffering ? null : progress,
                        backgroundColor: TerminalTheme.border,
                        color: hasPlaybackError
                            ? TerminalTheme.danger
                            : TerminalTheme.accent,
                      );
                    },
                  ),
                ),
              ),
              InkWell(
                onTap: _openNowPlayingSheet,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(12, 9, 8, 9),
                  child: Row(
                    children: [
                      Container(
                        width: 38,
                        height: 38,
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          color: hasPlaybackError
                              ? TerminalTheme.danger.withValues(alpha: 0.14)
                              : TerminalTheme.accentDim,
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: _c.isBuffering
                            ? const SizedBox(
                                width: 18,
                                height: 18,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: TerminalTheme.accent,
                                ),
                              )
                            : Icon(
                                hasPlaybackError
                                    ? Icons.error_outline_rounded
                                    : _c.isPlaying
                                        ? Icons.graphic_eq_rounded
                                        : Icons.music_note_rounded,
                                color: hasPlaybackError
                                    ? TerminalTheme.danger
                                    : TerminalTheme.accent,
                                size: 20,
                              ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              track.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: TerminalTheme.textPrimary,
                                fontWeight: FontWeight.w700,
                                fontSize: 13.5,
                              ),
                            ),
                            const SizedBox(height: 2),
                            if (_c.isBuffering)
                              const Text(
                                'Bağlanıyor...',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: TerminalTheme.textSecondary,
                                  fontSize: 11.5,
                                ),
                              )
                            else if (hasPlaybackError)
                              Text(
                                _friendlyPlaybackError(_c.statusMessage!),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: TerminalTheme.warning,
                                  fontSize: 11.5,
                                ),
                              )
                            else
                              ValueListenableBuilder<Duration>(
                                valueListenable: _c.positionListenable,
                                builder: (context, pos, _) => Text(
                                  '${track.artist}  •  ${_formatClock(pos.inSeconds)} / ${Track.formatDuration(_c.duration.inSeconds)}',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    color: TerminalTheme.textSecondary,
                                    fontSize: 11.5,
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 6),
                      if (hasPlaybackError)
                        TextButton(
                          style: TextButton.styleFrom(
                            backgroundColor: TerminalTheme.accentDim,
                            foregroundColor: TerminalTheme.accent,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 6,
                            ),
                            minimumSize: const Size(0, 36),
                            shape: const StadiumBorder(),
                          ),
                          onPressed: () {
                            HapticFeedback.selectionClick();
                            _c.retryCurrentTrack();
                          },
                          child: const Text(
                            'Tekrar Dene',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        )
                      else ...[
                        Material(
                          color: TerminalTheme.accent,
                          shape: const CircleBorder(),
                          child: InkWell(
                            customBorder: const CircleBorder(),
                            onTap: () {
                              HapticFeedback.selectionClick();
                              _c.togglePlayPause();
                            },
                            child: SizedBox(
                              width: 40,
                              height: 40,
                              child: Icon(
                                _c.isPlaying
                                    ? Icons.pause_rounded
                                    : Icons.play_arrow_rounded,
                                color: TerminalTheme.bg,
                                size: 24,
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 2),
                        IconButton(
                          tooltip: 'Sonraki',
                          onPressed: () {
                            HapticFeedback.selectionClick();
                            _c.next();
                          },
                          icon: const Icon(
                            Icons.skip_next_rounded,
                            color: TerminalTheme.textPrimary,
                            size: 26,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildBottomNav() {
    return Container(
      decoration: const BoxDecoration(
        color: TerminalTheme.bg,
        border: Border(
          top: BorderSide(color: TerminalTheme.border, width: 0.75),
        ),
      ),
      child: BottomNavigationBar(
        currentIndex: _tabIndex,
        onTap: (i) {
          HapticFeedback.selectionClick();
          setState(() {
            _tabIndex = i;
            _selectedArtist = null;
            if (i != 2) _closePlaylistDetail();
          });
          if (i == 1 &&
              _artistsSubTab == 0 &&
              _c.followedArtists.isNotEmpty &&
              _c.followedLatestTracks.isEmpty) {
            _c.loadFollowedLatestTracks();
          }
        },
        backgroundColor: TerminalTheme.bg,
        selectedItemColor: TerminalTheme.accent,
        unselectedItemColor: TerminalTheme.textMuted,
        type: BottomNavigationBarType.fixed,
        elevation: 0,
        selectedFontSize: 11.5,
        unselectedFontSize: 11,
        items: [
          const BottomNavigationBarItem(
            icon: Icon(Icons.explore_outlined),
            activeIcon: Icon(Icons.explore_rounded),
            label: 'Keşfet',
          ),
          const BottomNavigationBarItem(
            icon: Icon(Icons.person_outline_rounded),
            activeIcon: Icon(Icons.person_rounded),
            label: 'Sanatçılar',
          ),
          const BottomNavigationBarItem(
            icon: Icon(Icons.library_music_outlined),
            activeIcon: Icon(Icons.library_music_rounded),
            label: 'Listeler',
          ),
          BottomNavigationBarItem(
            icon: const Icon(Icons.queue_music_rounded),
            label: _c.queue.isEmpty ? 'Sıra' : 'Sıra (${_c.queue.length})',
          ),
        ],
      ),
    );
  }
}

String _formatClock(int seconds) {
  if (seconds <= 0) return '00:00';
  return Track.formatDuration(seconds);
}

String _friendlyPlaybackError(String raw) {
  final cleaned = raw.replaceFirst('playback error:', '').trim();
  if (cleaned.isEmpty ||
      cleaned.contains('Source error') ||
      cleaned.contains('403') ||
      cleaned.contains('502')) {
    return 'Ses akışı alınamadı — tekrar deneyin';
  }
  return cleaned;
}

class _SheetHandle extends StatelessWidget {
  const _SheetHandle();

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Container(
        width: 38,
        height: 4,
        decoration: BoxDecoration(
          color: TerminalTheme.border,
          borderRadius: BorderRadius.circular(TerminalTheme.radiusPill),
        ),
      ),
    );
  }
}

class _HeaderIconPill extends StatelessWidget {
  final IconData icon;
  final String tooltip;
  final bool showBadgeDot;
  final bool active;
  final VoidCallback onTap;

  const _HeaderIconPill({
    super.key,
    required this.icon,
    required this.tooltip,
    this.showBadgeDot = false,
    this.active = false,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: Material(
        color: active ? TerminalTheme.accentDim : TerminalTheme.surface,
        borderRadius: BorderRadius.circular(TerminalTheme.radiusPill),
        child: InkWell(
          borderRadius: BorderRadius.circular(TerminalTheme.radiusPill),
          onTap: onTap,
          child: Container(
            width: 40,
            height: 40,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(TerminalTheme.radiusPill),
              border: Border.all(
                color: active
                    ? TerminalTheme.accent.withValues(alpha: 0.5)
                    : TerminalTheme.border,
              ),
            ),
            child: Stack(
              alignment: Alignment.center,
              children: [
                Icon(
                  icon,
                  size: 19,
                  color: active
                      ? TerminalTheme.accent
                      : TerminalTheme.textPrimary,
                ),
                if (showBadgeDot)
                  Positioned(
                    top: 7,
                    right: 7,
                    child: Container(
                      width: 8,
                      height: 8,
                      decoration: BoxDecoration(
                        color: TerminalTheme.accent,
                        shape: BoxShape.circle,
                        border: Border.all(
                          color: TerminalTheme.bg,
                          width: 1.5,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _PillChip extends StatelessWidget {
  final String label;
  final bool active;
  final VoidCallback onTap;

  const _PillChip({
    required this.label,
    required this.active,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(TerminalTheme.radiusPill),
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 140),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: active ? TerminalTheme.accentDim : TerminalTheme.surface,
          borderRadius: BorderRadius.circular(TerminalTheme.radiusPill),
          border: Border.all(
            color: active
                ? TerminalTheme.accent.withValues(alpha: 0.6)
                : TerminalTheme.border,
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            color: active ? TerminalTheme.accent : TerminalTheme.textSecondary,
            fontWeight: active ? FontWeight.w700 : FontWeight.w500,
            fontSize: 12.5,
          ),
        ),
      ),
    );
  }
}

class _SegmentButton extends StatelessWidget {
  final String label;
  final bool active;
  final VoidCallback onTap;

  const _SegmentButton({
    super.key,
    required this.label,
    required this.active,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(TerminalTheme.radiusSm),
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 140),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: active ? TerminalTheme.accentDim : TerminalTheme.surface,
          borderRadius: BorderRadius.circular(TerminalTheme.radiusSm),
          border: Border.all(
            color: active
                ? TerminalTheme.accent.withValues(alpha: 0.55)
                : TerminalTheme.border,
          ),
        ),
        child: Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            color: active ? TerminalTheme.accent : TerminalTheme.textSecondary,
            fontWeight: active ? FontWeight.w700 : FontWeight.w500,
            fontSize: 12.5,
          ),
        ),
      ),
    );
  }
}

class _SettingsToggleTile extends StatelessWidget {
  final IconData icon;
  final String title;
  final String subtitle;
  final bool value;
  final String activeLabel;
  final VoidCallback onTap;

  const _SettingsToggleTile({
    super.key,
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.value,
    required this.activeLabel,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(TerminalTheme.radiusMd),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
        decoration: BoxDecoration(
          color: TerminalTheme.surfaceElevated,
          borderRadius: BorderRadius.circular(TerminalTheme.radiusMd),
          border: Border.all(color: TerminalTheme.border),
        ),
        child: Row(
          children: [
            Icon(icon, color: TerminalTheme.accent, size: 22),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: const TextStyle(
                      color: TerminalTheme.textPrimary,
                      fontWeight: FontWeight.w600,
                      fontSize: 14,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    subtitle,
                    style: const TextStyle(
                      color: TerminalTheme.textSecondary,
                      fontSize: 12,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
              decoration: BoxDecoration(
                color: value
                    ? TerminalTheme.accentDim
                    : TerminalTheme.surfaceMuted,
                borderRadius: BorderRadius.circular(TerminalTheme.radiusPill),
                border: Border.all(
                  color: value
                      ? TerminalTheme.accent.withValues(alpha: 0.5)
                      : TerminalTheme.border,
                ),
              ),
              child: Text(
                activeLabel,
                style: TextStyle(
                  fontFamily: TerminalTheme.monoFont,
                  color: value ? TerminalTheme.accent : TerminalTheme.textMuted,
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _LoadingState extends StatelessWidget {
  final String label;

  const _LoadingState({required this.label});

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const SizedBox(
            width: 24,
            height: 24,
            child: CircularProgressIndicator(
              strokeWidth: 2.2,
              color: TerminalTheme.accent,
            ),
          ),
          const SizedBox(height: 12),
          Text(
            label,
            style: const TextStyle(
              fontFamily: TerminalTheme.monoFont,
              color: TerminalTheme.textSecondary,
              fontSize: 12.5,
            ),
          ),
        ],
      ),
    );
  }
}

class _EmptyState extends StatelessWidget {
  final IconData icon;
  final String title;
  final String subtitle;
  final String? actionLabel;
  final VoidCallback? onAction;

  const _EmptyState({
    super.key,
    required this.icon,
    required this.title,
    required this.subtitle,
    this.actionLabel,
    this.onAction,
  });

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 52,
              height: 52,
              decoration: BoxDecoration(
                color: TerminalTheme.surfaceElevated,
                shape: BoxShape.circle,
                border: Border.all(color: TerminalTheme.border),
              ),
              child: Icon(icon, color: TerminalTheme.textMuted, size: 24),
            ),
            const SizedBox(height: 14),
            Text(
              title,
              textAlign: TextAlign.center,
              style: const TextStyle(
                color: TerminalTheme.textPrimary,
                fontWeight: FontWeight.w600,
                fontSize: 15,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              subtitle,
              textAlign: TextAlign.center,
              style: const TextStyle(
                color: TerminalTheme.textSecondary,
                fontSize: 13,
                height: 1.4,
              ),
            ),
            if (actionLabel != null && onAction != null) ...[
              const SizedBox(height: 16),
              ElevatedButton(
                style: ElevatedButton.styleFrom(
                  backgroundColor: TerminalTheme.accentDim,
                  foregroundColor: TerminalTheme.accent,
                  elevation: 0,
                  shape: const StadiumBorder(),
                  side: BorderSide(
                    color: TerminalTheme.accent.withValues(alpha: 0.5),
                  ),
                ),
                onPressed: onAction,
                child: Text(
                  actionLabel!,
                  style: const TextStyle(fontWeight: FontWeight.w700),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _NowPlayingSheet extends StatefulWidget {
  final PlayerController controller;
  final void Function(Track track) onOpenArtist;
  final void Function(Track track) onOpenTrackActions;
  final VoidCallback onOpenQueue;
  final void Function(String msg) onMessage;

  const _NowPlayingSheet({
    required this.controller,
    required this.onOpenArtist,
    required this.onOpenTrackActions,
    required this.onOpenQueue,
    required this.onMessage,
  });

  @override
  State<_NowPlayingSheet> createState() => _NowPlayingSheetState();
}

class _NowPlayingSheetState extends State<_NowPlayingSheet> {
  int? _lastSheetSig;

  PlayerController get _c => widget.controller;

  int _computeSheetSig() => Object.hashAll([
        _c.currentTrack?.videoId,
        _c.currentTrack?.title,
        _c.currentTrack?.artist,
        _c.currentTrack?.artistId,
        _c.duration.inMilliseconds,
        _c.isBuffering,
        _c.isPlaying,
        _c.statusMessage,
        _c.currentAudioQualityLabel,
        _c.autoRadio,
        _c.lowDataMode,
        _c.repeatMode,
        _c.loudnessNormalizationEnabled,
        _c.hasSleepTimer,
        _c.sleepTimerEndOfTrack,
        _c.sponsorBlockMode,
        _c.isCurrentTrackCached,
        _c.isCachingCurrentTrack,
        _c.audioCacheMaxMb,
        _c.queue.length,
        _c.currentIndex,
        _c.canShuffleQueue,
        _c.currentTrack != null && _c.isFavorite(_c.currentTrack!.videoId),
        _c.currentTrack != null &&
            _c.isFollowingArtist(
              _c.currentTrack!.artistId,
              _c.currentTrack!.artist,
            ),
      ]);

  @override
  void initState() {
    super.initState();
    _lastSheetSig = _computeSheetSig();
    _c.addListener(_onSheetUpdate);
  }

  void _onSheetUpdate() {
    if (!mounted) return;
    final sig = _computeSheetSig();
    if (sig != _lastSheetSig) {
      _lastSheetSig = sig;
      setState(() {});
    }
  }

  @override
  void dispose() {
    _c.removeListener(_onSheetUpdate);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final track = _c.currentTrack;
    if (track == null) {
      return const SizedBox.shrink();
    }

    final hasPlaybackError = !_c.isBuffering &&
        _c.statusMessage != null &&
        _c.statusMessage!.startsWith('playback error:');
    final isFav = _c.isFavorite(track.videoId);
    final isFollowing = _c.isFollowingArtist(track.artistId, track.artist);

    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
                const _SheetHandle(),
                const SizedBox(height: 14),
                Row(
                  children: [
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color: TerminalTheme.surface,
                        borderRadius: BorderRadius.circular(
                          TerminalTheme.radiusPill,
                        ),
                        border: Border.all(color: TerminalTheme.border),
                      ),
                      child: Text(
                      _c.lowDataMode ? 'TASARRUF MODU' : 'YÜKSEK SES',
                      style: const TextStyle(
                        fontFamily: TerminalTheme.monoFont,
                        color: TerminalTheme.textSecondary,
                        fontSize: 10.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  if (_c.currentAudioQualityLabel != null &&
                      _c.currentAudioQualityLabel!.trim().isNotEmpty) ...[
                    const SizedBox(width: 6),
                    Container(
                      key: const Key('audio_quality_pill'),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color: TerminalTheme.accentDim,
                        borderRadius: BorderRadius.circular(
                          TerminalTheme.radiusPill,
                        ),
                        border: Border.all(
                          color: TerminalTheme.accent.withValues(alpha: 0.45),
                        ),
                      ),
                      child: Text(
                        _c.currentAudioQualityLabel!,
                        style: const TextStyle(
                          fontFamily: TerminalTheme.monoFont,
                          color: TerminalTheme.accent,
                          fontSize: 10.5,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ],
                  const Spacer(),
                    ValueListenableBuilder<Duration?>(
                      valueListenable: _c.sleepTimerRemaining,
                      builder: (_, remaining, __) {
                        if (!_c.sleepTimerEndOfTrack && remaining == null) {
                          return const SizedBox.shrink();
                        }
                        final label = _c.sleepTimerEndOfTrack
                            ? 'Şarkı sonu'
                            : _formatSleepRemaining(remaining!);
                        return Padding(
                          padding: const EdgeInsets.only(right: 4),
                          child: InkWell(
                            borderRadius: BorderRadius.circular(
                              TerminalTheme.radiusPill,
                            ),
                            onTap: () => _showSleepTimerSheet(
                              context,
                              _c,
                              widget.onMessage,
                            ),
                            child: Container(
                              key: const Key('now_playing_sleep_pill'),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 3,
                              ),
                              decoration: BoxDecoration(
                                color: TerminalTheme.accentDim,
                                borderRadius: BorderRadius.circular(
                                  TerminalTheme.radiusPill,
                                ),
                                border: Border.all(
                                  color: TerminalTheme.accent.withValues(
                                    alpha: 0.45,
                                  ),
                                ),
                              ),
                              child: Text(
                                label,
                                style: const TextStyle(
                                  fontFamily: TerminalTheme.monoFont,
                                  color: TerminalTheme.accent,
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                    IconButton(
                      key: const Key('now_playing_sleep_btn'),
                      constraints: const BoxConstraints(
                        minWidth: 36,
                        minHeight: 36,
                      ),
                      padding: EdgeInsets.zero,
                      iconSize: 20,
                      tooltip: 'Uyku Zamanlayıcısı',
                      onPressed: () {
                        HapticFeedback.selectionClick();
                        _showSleepTimerSheet(context, _c, widget.onMessage);
                      },
                      icon: Icon(
                        Icons.bedtime_rounded,
                        color: _c.hasSleepTimer
                            ? TerminalTheme.accent
                            : TerminalTheme.textSecondary,
                      ),
                    ),
                    IconButton(
                      tooltip: 'Kapat',
                      onPressed: () => Navigator.of(context).pop(),
                      icon: const Icon(
                        Icons.keyboard_arrow_down_rounded,
                        color: TerminalTheme.textSecondary,
                        size: 28,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 18),
                Center(
                  child: Container(
                    width: 112,
                    height: 112,
                    decoration: BoxDecoration(
                      color: TerminalTheme.surface,
                      borderRadius: BorderRadius.circular(24),
                      border: Border.all(
                        color: hasPlaybackError
                            ? TerminalTheme.danger.withValues(alpha: 0.6)
                            : TerminalTheme.accent.withValues(alpha: 0.35),
                      ),
                    ),
                    child: Center(
                      child: _c.isBuffering
                          ? const SizedBox(
                              width: 34,
                              height: 34,
                              child: CircularProgressIndicator(
                                strokeWidth: 2.5,
                                color: TerminalTheme.accent,
                              ),
                            )
                          : Icon(
                              hasPlaybackError
                                  ? Icons.error_outline_rounded
                                  : _c.isPlaying
                                      ? Icons.graphic_eq_rounded
                                      : Icons.headphones_rounded,
                              size: 46,
                              color: hasPlaybackError
                                  ? TerminalTheme.danger
                                  : TerminalTheme.accent,
                            ),
                    ),
                  ),
                ),
                const SizedBox(height: 22),
                Text(
                  track.title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    color: TerminalTheme.textPrimary,
                    fontSize: 21,
                    fontWeight: FontWeight.w700,
                    letterSpacing: -0.3,
                    height: 1.25,
                  ),
                ),
                const SizedBox(height: 10),
                Center(
                  child: InkWell(
                    borderRadius: BorderRadius.circular(
                      TerminalTheme.radiusPill,
                    ),
                    onTap: () => widget.onOpenArtist(track),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 6,
                      ),
                      decoration: BoxDecoration(
                        color: TerminalTheme.surface,
                        borderRadius: BorderRadius.circular(
                          TerminalTheme.radiusPill,
                        ),
                        border: Border.all(color: TerminalTheme.border),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(
                            Icons.person_rounded,
                            size: 15,
                            color: TerminalTheme.accent,
                          ),
                          const SizedBox(width: 6),
                          Flexible(
                            child: Text(
                              track.artist,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: TerminalTheme.textSecondary,
                                fontSize: 13.5,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          const SizedBox(width: 4),
                          const Icon(
                            Icons.chevron_right_rounded,
                            size: 16,
                            color: TerminalTheme.textMuted,
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                if (hasPlaybackError) ...[
                  const SizedBox(height: 14),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 10,
                    ),
                    decoration: BoxDecoration(
                      color: TerminalTheme.danger.withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(
                        TerminalTheme.radiusMd,
                      ),
                      border: Border.all(
                        color: TerminalTheme.danger.withValues(alpha: 0.45),
                      ),
                    ),
                    child: Row(
                      children: [
                        const Icon(
                          Icons.warning_amber_rounded,
                          color: TerminalTheme.warning,
                          size: 18,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            _friendlyPlaybackError(_c.statusMessage!),
                            style: const TextStyle(
                              color: TerminalTheme.textPrimary,
                              fontSize: 12.5,
                            ),
                          ),
                        ),
                        TextButton(
                          onPressed: _c.retryCurrentTrack,
                          child: const Text(
                            'Tekrar Dene',
                            style: TextStyle(
                              color: TerminalTheme.accent,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
                const SizedBox(height: 16),
                _SponsorBlockSkipPill(
                  pillKey: const Key('now_playing_sponsorblock_pill'),
                  skipButtonKey: const Key('now_playing_sponsorblock_skip_btn'),
                  dismissButtonKey:
                      const Key('now_playing_sponsorblock_dismiss_btn'),
                  controller: _c,
                  compact: false,
                ),
                const SizedBox(height: 4),
                _NowPlayingProgressSection(controller: _c),
                const SizedBox(height: 18),
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    IconButton(
                      key: const Key('now_playing_repeat_btn'),
                      constraints: const BoxConstraints(
                        minWidth: 40,
                        minHeight: 40,
                      ),
                      padding: EdgeInsets.zero,
                      iconSize: 22,
                      tooltip: switch (_c.repeatMode) {
                        RepeatMode.off => 'Tekrar: Kapalı',
                        RepeatMode.all => 'Tekrar: Liste',
                        RepeatMode.one => 'Tekrar: Tek Şarkı',
                      },
                      onPressed: () {
                        HapticFeedback.selectionClick();
                        _c.cycleRepeatMode();
                      },
                      icon: Icon(
                        _c.repeatMode == RepeatMode.one
                            ? Icons.repeat_one_rounded
                            : Icons.repeat_rounded,
                        color: _c.repeatMode == RepeatMode.off
                            ? TerminalTheme.textMuted.withValues(alpha: 0.55)
                            : TerminalTheme.accent,
                      ),
                    ),
                    const SizedBox(width: 4),
                    IconButton(
                      constraints: const BoxConstraints(
                        minWidth: 44,
                        minHeight: 44,
                      ),
                      padding: EdgeInsets.zero,
                      iconSize: 32,
                      tooltip: 'Önceki',
                      onPressed: () {
                        HapticFeedback.selectionClick();
                        _c.previous();
                      },
                      icon: const Icon(
                        Icons.skip_previous_rounded,
                        color: TerminalTheme.textPrimary,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Material(
                      color: TerminalTheme.accent,
                      shape: const CircleBorder(),
                      child: InkWell(
                        customBorder: const CircleBorder(),
                        onTap: () {
                          HapticFeedback.selectionClick();
                          _c.togglePlayPause();
                        },
                        child: SizedBox(
                          width: 64,
                          height: 64,
                          child: Icon(
                            _c.isPlaying
                                ? Icons.pause_rounded
                                : Icons.play_arrow_rounded,
                            color: TerminalTheme.bg,
                            size: 36,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    IconButton(
                      constraints: const BoxConstraints(
                        minWidth: 44,
                        minHeight: 44,
                      ),
                      padding: EdgeInsets.zero,
                      iconSize: 32,
                      tooltip: 'Sonraki',
                      onPressed: () {
                        HapticFeedback.selectionClick();
                        _c.next();
                      },
                      icon: const Icon(
                        Icons.skip_next_rounded,
                        color: TerminalTheme.textPrimary,
                      ),
                    ),
                    const SizedBox(width: 4),
                    IconButton(
                      key: const Key('now_playing_shuffle_btn'),
                      constraints: const BoxConstraints(
                        minWidth: 40,
                        minHeight: 40,
                      ),
                      padding: EdgeInsets.zero,
                      iconSize: 22,
                      tooltip: 'Sırayı Karıştır',
                      onPressed: _c.canShuffleQueue
                          ? () {
                              HapticFeedback.selectionClick();
                              final count = _c.shuffleQueue();
                              if (count <= 0) {
                                widget.onMessage(
                                  'Karıştırılacak başka şarkı yok',
                                );
                              } else {
                                widget.onMessage(
                                  _c.currentTrack != null
                                      ? 'Sıradaki $count şarkı karıştırıldı'
                                      : '$count şarkı karıştırıldı',
                                );
                              }
                            }
                          : null,
                      icon: Icon(
                        Icons.shuffle_rounded,
                        color: _c.canShuffleQueue
                            ? TerminalTheme.accent
                            : TerminalTheme.textMuted.withValues(alpha: 0.45),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 22),
                Wrap(
                  alignment: WrapAlignment.center,
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    _ActionPill(
                      icon: isFav
                          ? Icons.star_rounded
                          : Icons.star_outline_rounded,
                      label: isFav ? 'Favori' : 'Favorile',
                      active: isFav,
                      onTap: () {
                        HapticFeedback.selectionClick();
                        _c.toggleFavorite(track);
                      },
                    ),
                    _ActionPill(
                      icon: Icons.playlist_add_rounded,
                      label: 'Listeye Ekle',
                      onTap: () => widget.onOpenTrackActions(track),
                    ),
                    _ActionPill(
                      icon: isFollowing
                          ? Icons.person_remove_rounded
                          : Icons.person_add_alt_1_rounded,
                      label: isFollowing ? 'Takipte' : 'Takip Et',
                      active: isFollowing,
                      onTap: () async {
                        HapticFeedback.selectionClick();
                        try {
                          final followed = await _c.toggleFollowArtist(
                            artistId: track.artistId,
                            artistName: track.artist,
                          );
                          widget.onMessage(
                            followed
                                ? '${track.artist} takip ediliyor'
                                : '${track.artist} takipten çıkarıldı',
                          );
                        } catch (e) {
                          widget.onMessage('İşlem başarısız: $e');
                        }
                      },
                    ),
                    _ActionPill(
                      icon: Icons.radio_rounded,
                      label: _c.autoRadio ? 'Radyo: Açık' : 'Radyo: Kapalı',
                      active: _c.autoRadio,
                      onTap: () {
                        HapticFeedback.selectionClick();
                        _c.toggleAutoRadio();
                      },
                    ),
                    _ActionPill(
                      icon: _c.lowDataMode
                          ? Icons.data_saver_on_rounded
                          : Icons.high_quality_rounded,
                      label: _c.lowDataMode ? 'Tasarruf' : 'Yüksek Ses',
                      active: _c.lowDataMode,
                      onTap: () {
                        HapticFeedback.selectionClick();
                        _c.toggleLowDataMode();
                      },
                    ),
                    _ActionPill(
                      key: const Key('now_playing_loudness_pill'),
                      icon: Icons.graphic_eq_rounded,
                      label: _c.loudnessNormalizationEnabled
                          ? 'Ses Dengeleme: Açık'
                          : 'Ses Dengeleme: Kapalı',
                      active: _c.loudnessNormalizationEnabled,
                      onTap: () {
                        HapticFeedback.selectionClick();
                        _c.toggleLoudnessNormalization();
                      },
                    ),
                    _ActionPill(
                      key: const Key('now_playing_lyrics_btn'),
                      icon: Icons.lyrics_rounded,
                      label: 'Sözler',
                      onTap: () {
                        HapticFeedback.selectionClick();
                        _showLyricsSheet(context, _c);
                      },
                    ),
                    _ActionPill(
                      key: const Key('now_playing_cache_btn'),
                      icon: _c.isCurrentTrackCached
                          ? Icons.offline_pin_rounded
                          : Icons.download_for_offline_outlined,
                      label: _c.isCachingCurrentTrack
                          ? 'Kaydediliyor...'
                          : _c.isCurrentTrackCached
                              ? 'Çevrimdışı Hazır'
                              : 'Önbelleğe Kaydet',
                      active: _c.isCurrentTrackCached,
                      onTap: () async {
                        if (_c.isCachingCurrentTrack) return;
                        HapticFeedback.selectionClick();
                        if (_c.isCurrentTrackCached) {
                          widget.onMessage(
                            'Bu şarkı çevrimdışı oynatma için hazır',
                          );
                          return;
                        }
                        if (_c.audioCacheMaxMb <= 0) {
                          widget.onMessage(
                            'Önbellek ayarlardan kapalı',
                          );
                          return;
                        }
                        final ok = await _c.cacheCurrentTrack();
                        widget.onMessage(
                          ok
                              ? 'Çevrimdışı önbelleğe kaydedildi'
                              : 'Önbelleğe kaydedilemedi',
                        );
                      },
                    ),
                    _ActionPill(
                      icon: Icons.queue_music_rounded,
                      label: 'Sıra (${_c.queue.length})',
                      onTap: widget.onOpenQueue,
                    ),
                  ],
                ),
              ],
            ),
          ),
        );
  }
}

String _formatSleepRemaining(Duration d) {
  final totalSeconds = d.inSeconds < 0 ? 0 : d.inSeconds;
  final hours = totalSeconds ~/ 3600;
  final minutes = (totalSeconds % 3600) ~/ 60;
  final seconds = totalSeconds % 60;
  final mm = minutes.toString().padLeft(2, '0');
  final ss = seconds.toString().padLeft(2, '0');
  if (hours > 0) {
    return '$hours:$mm:$ss';
  }
  return '$mm:$ss';
}

Future<void> _showSleepTimerSheet(
  BuildContext context,
  PlayerController controller,
  void Function(String msg) onMessage,
) async {
  await showModalBottomSheet<void>(
    context: context,
    backgroundColor: TerminalTheme.surface,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      side: BorderSide(color: TerminalTheme.border),
    ),
    builder: (ctx) => SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 10, 16, 18),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const _SheetHandle(),
            const SizedBox(height: 12),
            const Text(
              'Uyku Zamanlayıcısı',
              style: TextStyle(
                color: TerminalTheme.textPrimary,
                fontSize: 16,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 10),
            for (final mins in const [15, 30, 45, 60])
              ListTile(
                key: Key('sleep_opt_$mins'),
                dense: true,
                contentPadding: const EdgeInsets.symmetric(horizontal: 4),
                leading: const Icon(
                  Icons.timer_outlined,
                  color: TerminalTheme.accent,
                  size: 20,
                ),
                title: Text(
                  '$mins dk',
                  style: const TextStyle(
                    color: TerminalTheme.textPrimary,
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                onTap: () {
                  controller.setSleepTimerMinutes(mins);
                  Navigator.pop(ctx);
                  onMessage('Uyku zamanlayıcısı: $mins dk');
                },
              ),
            ListTile(
              key: const Key('sleep_opt_eot'),
              dense: true,
              contentPadding: const EdgeInsets.symmetric(horizontal: 4),
              leading: Icon(
                Icons.music_off_rounded,
                color: controller.sleepTimerEndOfTrack
                    ? TerminalTheme.accent
                    : TerminalTheme.textSecondary,
                size: 20,
              ),
              title: Text(
                'Şarkı Sonunda Dur',
                style: TextStyle(
                  color: controller.sleepTimerEndOfTrack
                      ? TerminalTheme.accent
                      : TerminalTheme.textPrimary,
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                ),
              ),
              onTap: () {
                controller.setSleepTimerEndOfTrack();
                Navigator.pop(ctx);
                onMessage('Şarkı sonunda durdurulacak');
              },
            ),
            if (controller.hasSleepTimer)
              ListTile(
                key: const Key('sleep_opt_cancel'),
                dense: true,
                contentPadding: const EdgeInsets.symmetric(horizontal: 4),
                leading: const Icon(
                  Icons.close_rounded,
                  color: TerminalTheme.danger,
                  size: 20,
                ),
                title: const Text(
                  'İptal',
                  style: TextStyle(
                    color: TerminalTheme.danger,
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                onTap: () {
                  controller.cancelSleepTimer();
                  Navigator.pop(ctx);
                  onMessage('Uyku zamanlayıcısı iptal edildi');
                },
              ),
          ],
        ),
      ),
    ),
  );
}

class _NowPlayingProgressSection extends StatefulWidget {
  final PlayerController controller;

  const _NowPlayingProgressSection({required this.controller});

  @override
  State<_NowPlayingProgressSection> createState() =>
      _NowPlayingProgressSectionState();
}

class _NowPlayingProgressSectionState
    extends State<_NowPlayingProgressSection> {
  double? _dragValue;

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.controller;
    return RepaintBoundary(
      child: ValueListenableBuilder<Duration>(
        valueListenable: ctrl.positionListenable,
        builder: (context, pos, _) {
          final totalMs = ctrl.duration.inMilliseconds;
          final posMs =
              pos.inMilliseconds.clamp(0, totalMs > 0 ? totalMs : 1);
          final progress = totalMs > 0 ? posMs / totalMs : 0.0;
          final sliderValue = (_dragValue ?? progress).clamp(0.0, 1.0);
          final displaySeconds = _dragValue != null && totalMs > 0
              ? ((totalMs * sliderValue) / 1000).round()
              : pos.inSeconds;

          return Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SliderTheme(
                data: const SliderThemeData(
                  trackHeight: 4,
                  thumbShape: RoundSliderThumbShape(enabledThumbRadius: 7),
                  overlayShape: RoundSliderOverlayShape(overlayRadius: 16),
                  activeTrackColor: TerminalTheme.accent,
                  inactiveTrackColor: TerminalTheme.border,
                  thumbColor: TerminalTheme.accent,
                ),
                child: Slider(
                  key: const Key('now_playing_slider'),
                  value: sliderValue,
                  onChangeStart: totalMs > 0
                      ? (v) => setState(() => _dragValue = v)
                      : null,
                  onChanged: totalMs > 0
                      ? (v) => setState(() => _dragValue = v)
                      : null,
                  onChangeEnd: totalMs > 0
                      ? (v) {
                          setState(() => _dragValue = null);
                          ctrl.seek(
                            Duration(milliseconds: (totalMs * v).round()),
                          );
                        }
                      : null,
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(
                      _formatClock(displaySeconds),
                      style: TerminalTheme.monoTime,
                    ),
                    Text(
                      Track.formatDuration(ctrl.duration.inSeconds),
                      style: TerminalTheme.monoTime,
                    ),
                  ],
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

class _ActionPill extends StatelessWidget {
  final IconData icon;
  final String label;
  final bool active;
  final VoidCallback onTap;

  const _ActionPill({
    super.key,
    required this.icon,
    required this.label,
    this.active = false,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(TerminalTheme.radiusPill),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: active ? TerminalTheme.accentDim : TerminalTheme.surface,
          borderRadius: BorderRadius.circular(TerminalTheme.radiusPill),
          border: Border.all(
            color: active
                ? TerminalTheme.accent.withValues(alpha: 0.55)
                : TerminalTheme.border,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              icon,
              size: 16,
              color:
                  active ? TerminalTheme.accent : TerminalTheme.textSecondary,
            ),
            const SizedBox(width: 6),
            Text(
              label,
              style: TextStyle(
                color:
                    active ? TerminalTheme.accent : TerminalTheme.textPrimary,
                fontSize: 12,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _PlaylistTile extends StatelessWidget {
  final IconData icon;
  final String title;
  final int count;
  final VoidCallback onTap;
  final VoidCallback? onDelete;

  const _PlaylistTile({
    required this.icon,
    required this.title,
    required this.count,
    required this.onTap,
    this.onDelete,
  });

  @override
  Widget build(BuildContext context) {
    return Material(
      color: TerminalTheme.surface,
      borderRadius: BorderRadius.circular(TerminalTheme.radiusMd),
      child: InkWell(
        borderRadius: BorderRadius.circular(TerminalTheme.radiusMd),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 13),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(TerminalTheme.radiusMd),
            border: Border.all(color: TerminalTheme.border),
          ),
          child: Row(
            children: [
              Container(
                width: 38,
                height: 38,
                decoration: BoxDecoration(
                  color: TerminalTheme.accentDim,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Icon(icon, color: TerminalTheme.accent, size: 20),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: const TextStyle(
                        color: TerminalTheme.textPrimary,
                        fontWeight: FontWeight.w600,
                        fontSize: 14.5,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '$count şarkı',
                      style: const TextStyle(
                        fontFamily: TerminalTheme.monoFont,
                        color: TerminalTheme.textMuted,
                        fontSize: 11.5,
                      ),
                    ),
                  ],
                ),
              ),
              if (onDelete != null)
                IconButton(
                  visualDensity: VisualDensity.compact,
                  tooltip: 'Sil',
                  onPressed: onDelete,
                  icon: const Icon(
                    Icons.delete_outline_rounded,
                    size: 19,
                    color: TerminalTheme.textMuted,
                  ),
                ),
              const Icon(
                Icons.chevron_right_rounded,
                color: TerminalTheme.textMuted,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _CreatePlaylistDialog extends StatefulWidget {
  const _CreatePlaylistDialog();

  @override
  State<_CreatePlaylistDialog> createState() => _CreatePlaylistDialogState();
}

class _CreatePlaylistDialogState extends State<_CreatePlaylistDialog> {
  final TextEditingController _nameCtrl = TextEditingController();

  @override
  void dispose() {
    _nameCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: TerminalTheme.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(TerminalTheme.radiusLg),
        side: const BorderSide(color: TerminalTheme.border),
      ),
      title: const Text(
        'Yeni Liste Oluştur',
        style: TextStyle(
          color: TerminalTheme.textPrimary,
          fontSize: 16,
          fontWeight: FontWeight.w700,
        ),
      ),
      content: TextField(
        controller: _nameCtrl,
        autofocus: true,
        style: const TextStyle(color: TerminalTheme.textPrimary),
        cursorColor: TerminalTheme.accent,
        decoration: _inputDecoration('Örn: Gece, Spor, Yol...'),
        onSubmitted: (val) => Navigator.of(context).pop(val.trim()),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text(
            'İptal',
            style: TextStyle(color: TerminalTheme.textSecondary),
          ),
        ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(_nameCtrl.text.trim()),
          child: const Text(
            'Oluştur',
            style: TextStyle(
              color: TerminalTheme.accent,
              fontWeight: FontWeight.w700,
            ),
          ),
        ),
      ],
    );
  }
}

class _HoverTrackCard extends StatefulWidget {
  final Track track;
  final int index;
  final bool isCurrent;
  final bool isPlaying;
  final bool isFav;
  final String? tagLabel;
  final VoidCallback onTap;
  final VoidCallback onLongPress;
  final VoidCallback onToggleFav;
  final VoidCallback onMore;
  final VoidCallback? onRemove;

  const _HoverTrackCard({
    required this.track,
    required this.index,
    required this.isCurrent,
    required this.isPlaying,
    required this.isFav,
    this.tagLabel,
    required this.onTap,
    required this.onLongPress,
    required this.onToggleFav,
    required this.onMore,
    this.onRemove,
  });

  @override
  State<_HoverTrackCard> createState() => _HoverTrackCardState();
}

class _HoverTrackCardState extends State<_HoverTrackCard> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final track = widget.track;
    final isCurrent = widget.isCurrent;
    final showActions = _hovered;

    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: Material(
        color: isCurrent
            ? TerminalTheme.accentSoft.withValues(alpha: 0.7)
            : _hovered
                ? TerminalTheme.surfaceElevated
                : TerminalTheme.surface,
        borderRadius: BorderRadius.circular(TerminalTheme.radiusMd),
        child: InkWell(
          borderRadius: BorderRadius.circular(TerminalTheme.radiusMd),
          onTap: widget.onTap,
          onLongPress: widget.onLongPress,
          child: Container(
            padding: const EdgeInsets.fromLTRB(12, 10, 10, 10),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(TerminalTheme.radiusMd),
              border: Border.all(
                color: isCurrent
                    ? TerminalTheme.accent.withValues(alpha: 0.55)
                    : _hovered
                        ? TerminalTheme.accent.withValues(alpha: 0.35)
                        : TerminalTheme.border,
              ),
            ),
            child: Row(
              children: [
                Container(
                  width: 34,
                  height: 34,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: isCurrent
                        ? TerminalTheme.accentDim
                        : TerminalTheme.surfaceElevated,
                    borderRadius: BorderRadius.circular(TerminalTheme.radiusSm),
                  ),
                  child: isCurrent
                      ? Icon(
                          widget.isPlaying
                              ? Icons.graphic_eq_rounded
                              : Icons.play_arrow_rounded,
                          color: TerminalTheme.accent,
                          size: 18,
                        )
                      : _hovered
                          ? const Icon(
                              Icons.play_arrow_rounded,
                              color: TerminalTheme.accent,
                              size: 19,
                            )
                          : Text(
                              '${widget.index + 1}'.padLeft(2, '0'),
                              style: const TextStyle(
                                fontFamily: TerminalTheme.monoFont,
                                color: TerminalTheme.textMuted,
                                fontWeight: FontWeight.w600,
                                fontSize: 11.5,
                              ),
                            ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        track.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: isCurrent
                              ? TerminalTheme.accent
                              : TerminalTheme.textPrimary,
                          fontWeight: FontWeight.w600,
                          fontSize: 14.5,
                          height: 1.25,
                        ),
                      ),
                      const SizedBox(height: 3),
                      Row(
                        children: [
                          if (widget.tagLabel != null) ...[
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 4,
                                vertical: 1,
                              ),
                              decoration: BoxDecoration(
                                color: TerminalTheme.accentDim,
                                borderRadius: BorderRadius.circular(4),
                              ),
                              child: Text(
                                widget.tagLabel!,
                                style: const TextStyle(
                                  fontFamily: TerminalTheme.monoFont,
                                  color: TerminalTheme.accent,
                                  fontSize: 9,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                            const SizedBox(width: 6),
                          ],
                          Flexible(
                            child: Text(
                              track.artist,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: TerminalTheme.textSecondary,
                                fontSize: 12.5,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                if (showActions) ...[
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    constraints: const BoxConstraints(
                      minWidth: 32,
                      minHeight: 32,
                    ),
                    padding: EdgeInsets.zero,
                    tooltip:
                        widget.isFav ? 'Favoriden çıkar' : 'Favoriye ekle',
                    onPressed: widget.onToggleFav,
                    icon: Icon(
                      widget.isFav
                          ? Icons.star_rounded
                          : Icons.star_outline_rounded,
                      size: 19,
                      color: widget.isFav
                          ? TerminalTheme.accent
                          : TerminalTheme.textSecondary,
                    ),
                  ),
                  if (widget.onRemove != null)
                    IconButton(
                      visualDensity: VisualDensity.compact,
                      constraints: const BoxConstraints(
                        minWidth: 32,
                        minHeight: 32,
                      ),
                      padding: EdgeInsets.zero,
                      tooltip: 'Listeden çıkar',
                      onPressed: widget.onRemove,
                      icon: const Icon(
                        Icons.remove_circle_outline_rounded,
                        size: 19,
                        color: TerminalTheme.danger,
                      ),
                    )
                  else
                    IconButton(
                      visualDensity: VisualDensity.compact,
                      constraints: const BoxConstraints(
                        minWidth: 32,
                        minHeight: 32,
                      ),
                      padding: EdgeInsets.zero,
                      tooltip: 'İşlemler',
                      onPressed: widget.onMore,
                      icon: const Icon(
                        Icons.more_horiz_rounded,
                        size: 20,
                        color: TerminalTheme.textPrimary,
                      ),
                    ),
                ] else ...[
                  if (widget.isFav) ...[
                    const Icon(
                      Icons.star_rounded,
                      size: 14,
                      color: TerminalTheme.accent,
                    ),
                    const SizedBox(width: 6),
                  ],
                  Text(
                    track.formattedDuration,
                    style: const TextStyle(
                      fontFamily: TerminalTheme.monoFont,
                      color: TerminalTheme.textMuted,
                      fontSize: 11,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _HoverArtistCard extends StatefulWidget {
  final DiscoverArtist artist;
  final bool followed;
  final VoidCallback onTap;
  final VoidCallback onLongPress;
  final VoidCallback onToggleFollow;
  final VoidCallback onShowActions;

  const _HoverArtistCard({
    required this.artist,
    required this.followed,
    required this.onTap,
    required this.onLongPress,
    required this.onToggleFollow,
    required this.onShowActions,
  });

  @override
  State<_HoverArtistCard> createState() => _HoverArtistCardState();
}

class _HoverArtistCardState extends State<_HoverArtistCard> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final artist = widget.artist;
    final initial =
        artist.name.isNotEmpty ? artist.name.characters.first.toUpperCase() : '?';

    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: Material(
        color: _hovered ? TerminalTheme.surfaceElevated : TerminalTheme.surface,
        borderRadius: BorderRadius.circular(TerminalTheme.radiusMd),
        child: InkWell(
          borderRadius: BorderRadius.circular(TerminalTheme.radiusMd),
          onTap: widget.onTap,
          onLongPress: widget.onLongPress,
          child: Container(
            width: 118,
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(TerminalTheme.radiusMd),
              border: Border.all(
                color: _hovered || widget.followed
                    ? TerminalTheme.accent.withValues(alpha: 0.45)
                    : TerminalTheme.border,
              ),
            ),
            child: Stack(
              children: [
                Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Stack(
                        children: [
                          CircleAvatar(
                            radius: 22,
                            backgroundColor: TerminalTheme.accentDim,
                            child: Text(
                              initial,
                              style: const TextStyle(
                                color: TerminalTheme.accent,
                                fontWeight: FontWeight.w800,
                                fontSize: 17,
                              ),
                            ),
                          ),
                          if (widget.followed)
                            Positioned(
                              right: 0,
                              bottom: 0,
                              child: Container(
                                width: 15,
                                height: 15,
                                decoration: BoxDecoration(
                                  color: TerminalTheme.accent,
                                  shape: BoxShape.circle,
                                  border: Border.all(
                                    color: TerminalTheme.surface,
                                    width: 1.5,
                                  ),
                                ),
                                child: const Icon(
                                  Icons.check_rounded,
                                  size: 10,
                                  color: TerminalTheme.bg,
                                ),
                              ),
                            ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Text(
                        artist.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          color: TerminalTheme.textPrimary,
                          fontWeight: FontWeight.w600,
                          fontSize: 12.5,
                        ),
                      ),
                      if (artist.subtitle.isNotEmpty)
                        Text(
                          artist.subtitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                            fontFamily: TerminalTheme.monoFont,
                            color: TerminalTheme.textMuted,
                            fontSize: 9.5,
                          ),
                        ),
                    ],
                  ),
                ),
                if (_hovered)
                  Positioned(
                    top: -4,
                    right: -4,
                    child: Material(
                      color: TerminalTheme.bg.withValues(alpha: 0.85),
                      shape: const CircleBorder(),
                      child: InkWell(
                        customBorder: const CircleBorder(),
                        onTap: widget.onShowActions,
                        child: const Padding(
                          padding: EdgeInsets.all(4),
                          child: Icon(
                            Icons.more_horiz_rounded,
                            size: 16,
                            color: TerminalTheme.accent,
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _ArtistTile extends StatefulWidget {
  final String name;
  final bool followed;
  final VoidCallback onTap;
  final VoidCallback onLongPress;
  final VoidCallback onToggleFollow;
  final VoidCallback onBlock;

  const _ArtistTile({
    required this.name,
    required this.followed,
    required this.onTap,
    required this.onLongPress,
    required this.onToggleFollow,
    required this.onBlock,
  });

  @override
  State<_ArtistTile> createState() => _ArtistTileState();
}

class _ArtistTileState extends State<_ArtistTile> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final initial = widget.name.isNotEmpty
        ? widget.name.characters.first.toUpperCase()
        : '?';
    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: Material(
        color: _hovered ? TerminalTheme.surfaceElevated : TerminalTheme.surface,
        borderRadius: BorderRadius.circular(TerminalTheme.radiusMd),
        child: InkWell(
          borderRadius: BorderRadius.circular(TerminalTheme.radiusMd),
          onTap: widget.onTap,
          onLongPress: widget.onLongPress,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(TerminalTheme.radiusMd),
              border: Border.all(
                color: _hovered
                    ? TerminalTheme.accent.withValues(alpha: 0.35)
                    : TerminalTheme.border,
              ),
            ),
            child: Row(
              children: [
                CircleAvatar(
                  radius: 18,
                  backgroundColor: TerminalTheme.accentDim,
                  child: Text(
                    initial,
                    style: const TextStyle(
                      color: TerminalTheme.accent,
                      fontWeight: FontWeight.w700,
                      fontSize: 14,
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    widget.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: TerminalTheme.textPrimary,
                      fontWeight: FontWeight.w600,
                      fontSize: 14.5,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                if (_hovered) ...[
                  InkWell(
                    borderRadius:
                        BorderRadius.circular(TerminalTheme.radiusPill),
                    onTap: widget.onToggleFollow,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 5,
                      ),
                      decoration: BoxDecoration(
                        color: widget.followed
                            ? TerminalTheme.surfaceMuted
                            : TerminalTheme.accentDim,
                        borderRadius: BorderRadius.circular(
                          TerminalTheme.radiusPill,
                        ),
                        border: Border.all(
                          color: widget.followed
                              ? TerminalTheme.border
                              : TerminalTheme.accent.withValues(alpha: 0.5),
                        ),
                      ),
                      child: Text(
                        widget.followed ? 'Bırak' : 'Takip Et',
                        style: TextStyle(
                          color: widget.followed
                              ? TerminalTheme.textSecondary
                              : TerminalTheme.accent,
                          fontSize: 11.5,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 4),
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    constraints: const BoxConstraints(
                      minWidth: 30,
                      minHeight: 30,
                    ),
                    padding: EdgeInsets.zero,
                    tooltip: 'Sanatçıyı Engelle',
                    onPressed: widget.onBlock,
                    icon: const Icon(
                      Icons.block_rounded,
                      size: 18,
                      color: TerminalTheme.danger,
                    ),
                  ),
                ] else ...[
                  if (widget.followed)
                    const Text(
                      'Takipte',
                      style: TextStyle(
                        fontFamily: TerminalTheme.monoFont,
                        color: TerminalTheme.accent,
                        fontSize: 10.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  const SizedBox(width: 4),
                  const Icon(
                    Icons.chevron_right_rounded,
                    size: 18,
                    color: TerminalTheme.textMuted,
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

InputDecoration _inputDecoration(String hint, {Widget? suffixIcon}) {
  return InputDecoration(
    hintText: hint,
    hintStyle: const TextStyle(color: TerminalTheme.textMuted, fontSize: 13),
    filled: true,
    fillColor: TerminalTheme.bg,
    isDense: true,
    contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
    suffixIcon: suffixIcon,
    border: OutlineInputBorder(
      borderRadius: BorderRadius.circular(10),
      borderSide: const BorderSide(color: TerminalTheme.border),
    ),
    enabledBorder: OutlineInputBorder(
      borderRadius: BorderRadius.circular(10),
      borderSide: const BorderSide(color: TerminalTheme.border),
    ),
    focusedBorder: OutlineInputBorder(
      borderRadius: BorderRadius.circular(10),
      borderSide: const BorderSide(color: TerminalTheme.accent),
    ),
  );
}

class _SyncSheet extends StatefulWidget {
  final PlayerController controller;
  final bool hasSavedGithubToken;
  final String initialLanAddr;
  final void Function(String addr) onLanAddrSaved;
  final void Function(String msg) onMessage;

  const _SyncSheet({
    required this.controller,
    required this.hasSavedGithubToken,
    required this.initialLanAddr,
    required this.onLanAddrSaved,
    required this.onMessage,
  });

  @override
  State<_SyncSheet> createState() => _SyncSheetState();
}

class _SyncSheetState extends State<_SyncSheet> {
  final TextEditingController _clientIdCtrl = TextEditingController();
  final TextEditingController _clientSecretCtrl = TextEditingController();
  final TextEditingController _passphraseCtrl = TextEditingController();
  final TextEditingController _gistTokenCtrl = TextEditingController();
  late final TextEditingController _lanAddrCtrl;
  final TextEditingController _lanPinCtrl = TextEditingController();

  GoogleSyncStatus? _status;
  bool _loadingStatus = true;
  bool _busy = false;
  late bool _hasSavedGithubToken;
  bool _obscureSecret = true;
  bool _obscurePassphrase = true;
  bool _showSetupGuide = false;
  bool _showOtherMethods = false;
  int _otherMethodTab = 0; // 0: LAN, 1: Gist, 2: JSON
  String? _feedback;
  bool _isError = false;

  PlayerController get _c => widget.controller;

  @override
  void initState() {
    super.initState();
    _hasSavedGithubToken = widget.hasSavedGithubToken;
    _lanAddrCtrl = TextEditingController(text: widget.initialLanAddr);
    _loadStatus();
  }

  @override
  void dispose() {
    _clientIdCtrl.dispose();
    _clientSecretCtrl.dispose();
    _passphraseCtrl.dispose();
    _gistTokenCtrl.dispose();
    _lanAddrCtrl.dispose();
    _lanPinCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadStatus() async {
    try {
      final s = await _c.getGoogleSyncStatus();
      if (!mounted) return;
      if (s.clientId != null && s.clientId!.isNotEmpty) {
        _clientIdCtrl.text = s.clientId!;
      }
      setState(() {
        _status = s;
        _loadingStatus = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _status = const GoogleSyncStatus(isConnected: false);
        _loadingStatus = false;
      });
    }
  }

  Future<void> _connectGoogle() async {
    final cid = _clientIdCtrl.text.trim();
    if (cid.isEmpty) {
      setState(() {
        _feedback = 'Lütfen Google OAuth Client ID girin.';
        _isError = true;
      });
      return;
    }
    setState(() {
      _busy = true;
      _feedback = 'Tarayıcıda Google güvenli oturum açılıyor...';
      _isError = false;
    });
    try {
      final secret = _clientSecretCtrl.text.trim();
      final pass = _passphraseCtrl.text.trim();
      final status = await _c.connectGoogleSync(
        clientId: cid,
        clientSecret: secret.isEmpty ? null : secret,
        passphrase: pass.isEmpty ? null : pass,
      );
      if (!mounted) return;
      setState(() {
        _status = status;
        _busy = false;
        _feedback = 'Google hesabınız güvenle bağlandı.';
        _isError = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _feedback =
            'Bağlantı hatası: ${PlayerController.sanitizeErrorMessage(e)}';
        _isError = true;
      });
    }
  }

  Future<void> _syncGoogleNow() async {
    setState(() {
      _busy = true;
      _feedback = 'Gizli drive.appdata ile eşitleniyor...';
      _isError = false;
    });
    try {
      final summary = await _c.syncWithGoogle();
      final refreshed = await _c.getGoogleSyncStatus();
      if (!mounted) return;
      setState(() {
        _status = refreshed;
        _busy = false;
        _feedback = summary;
        _isError = false;
      });
      widget.onMessage(summary);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _feedback =
            'Eşitleme hatası: ${PlayerController.sanitizeErrorMessage(e)}';
        _isError = true;
      });
    }
  }

  Future<void> _disconnectGoogle() async {
    setState(() {
      _busy = true;
      _feedback = 'Yetki iptal ediliyor ve anahtarlar siliniyor...';
      _isError = false;
    });
    try {
      await _c.disconnectGoogleSync();
      final refreshed = await _c.getGoogleSyncStatus();
      if (!mounted) return;
      setState(() {
        _status = refreshed;
        _busy = false;
        _feedback = 'Bağlantı kesildi ve Google yetkisi iptal edildi.';
        _isError = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _feedback = 'İptal hatası: ${PlayerController.sanitizeErrorMessage(e)}';
        _isError = true;
      });
    }
  }

  Future<void> _runLanSync() async {
    final addr = _lanAddrCtrl.text.trim();
    final pin = _lanPinCtrl.text.trim();
    if (addr.isEmpty || pin.isEmpty) {
      setState(() {
        _feedback = 'PC adresi ve 4-8 haneli PIN gerekli.';
        _isError = true;
      });
      return;
    }
    setState(() {
      _busy = true;
      _feedback = null;
      _isError = false;
    });
    try {
      widget.onLanAddrSaved(addr);
      final msg = await _c.syncWithPc(addr, pin);
      if (!mounted) return;
      setState(() {
        _busy = false;
        _feedback = msg;
        _isError = false;
      });
      widget.onMessage(msg);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _feedback =
            'Wi-Fi sync hatası: ${PlayerController.sanitizeErrorMessage(e)}';
        _isError = true;
      });
    }
  }

  Future<void> _runGistSync() async {
    final tok = _gistTokenCtrl.text.trim();
    if (tok.isEmpty && !_hasSavedGithubToken) {
      setState(() {
        _feedback = 'GitHub Token gerekli.';
        _isError = true;
      });
      return;
    }
    setState(() {
      _busy = true;
      _feedback = null;
      _isError = false;
    });
    try {
      final msg = await _c.syncWithGithubGist(tok);
      if (!mounted) return;
      _gistTokenCtrl.clear();
      setState(() {
        _busy = false;
        _hasSavedGithubToken = true;
        _feedback = msg;
        _isError = false;
      });
      widget.onMessage(msg);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _feedback =
            'Gist sync hatası: ${PlayerController.sanitizeErrorMessage(e)}';
        _isError = true;
      });
    }
  }

  String _formatDateTime(DateTime dt) {
    final local = dt.toLocal();
    final hh = local.hour.toString().padLeft(2, '0');
    final mm = local.minute.toString().padLeft(2, '0');
    return '${local.day.toString().padLeft(2, '0')}.${local.month.toString().padLeft(2, '0')}.${local.year} $hh:$mm';
  }

  @override
  Widget build(BuildContext context) {
    final bottomInset = MediaQuery.of(context).viewInsets.bottom;
    final maxHeight = MediaQuery.of(context).size.height * 0.88;
    final connected = _status?.isConnected == true;

    return SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: maxHeight),
        child: Padding(
          padding: EdgeInsets.only(bottom: bottomInset),
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const _SheetHandle(),
                const SizedBox(height: 12),
                Row(
                  children: [
                    const Expanded(
                      child: Text(
                        'Google Hesabı ile Güvenli Eşitle',
                        style: TextStyle(
                          color: TerminalTheme.textPrimary,
                          fontSize: 16.5,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    IconButton(
                      visualDensity: VisualDensity.compact,
                      onPressed: () => Navigator.of(context).pop(),
                      icon: const Icon(
                        Icons.close_rounded,
                        color: TerminalTheme.textMuted,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                // Green Security Shield Banner
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: TerminalTheme.accentDim,
                    borderRadius: BorderRadius.circular(TerminalTheme.radiusMd),
                    border: Border.all(
                      color: TerminalTheme.accent.withValues(alpha: 0.45),
                    ),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Row(
                        children: [
                          Icon(
                            Icons.verified_user_rounded,
                            color: TerminalTheme.accent,
                            size: 18,
                          ),
                          SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              'En Düşük Yetki Güvenlik Garantisi',
                              style: TextStyle(
                                color: TerminalTheme.accent,
                                fontWeight: FontWeight.w700,
                                fontSize: 13,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      _securityBullet(
                        'Yalnızca gizli drive.appdata uygulama alanı kullanılır.',
                      ),
                      const SizedBox(height: 4),
                      _securityBullet(
                        "Drive dosyalarınıza, Gmail'inize veya YouTube geçmişinize ASLA erişilmez.",
                      ),
                      const SizedBox(height: 4),
                      _securityBullet(
                        'Oturum anahtarları Android Keystore donanım şifrelemesi ile saklanır.',
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 14),
                if (_loadingStatus)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 16),
                    child: _LoadingState(label: 'Bağlantı durumu kontrol ediliyor...'),
                  )
                else if (connected) ...[
                  Container(
                    padding: const EdgeInsets.all(14),
                    decoration: BoxDecoration(
                      color: TerminalTheme.surfaceElevated,
                      borderRadius: BorderRadius.circular(
                        TerminalTheme.radiusMd,
                      ),
                      border: Border.all(color: TerminalTheme.border),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Container(
                              width: 9,
                              height: 9,
                              decoration: const BoxDecoration(
                                color: TerminalTheme.accent,
                                shape: BoxShape.circle,
                              ),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                _status?.accountEmail ?? 'Bağlı Google Hesabı',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: TerminalTheme.textPrimary,
                                  fontWeight: FontWeight.w700,
                                  fontSize: 14,
                                ),
                              ),
                            ),
                            if (_status?.hasPassphrase == true)
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 7,
                                  vertical: 2,
                                ),
                                decoration: BoxDecoration(
                                  color: TerminalTheme.accentDim,
                                  borderRadius: BorderRadius.circular(
                                    TerminalTheme.radiusPill,
                                  ),
                                ),
                                child: const Text(
                                  'E2E ŞİFRELİ',
                                  style: TextStyle(
                                    fontFamily: TerminalTheme.monoFont,
                                    color: TerminalTheme.accent,
                                    fontSize: 10,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                              ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        Text(
                          _status?.lastSyncedAt != null
                              ? 'Son eşitleme: ${_formatDateTime(_status!.lastSyncedAt!)}'
                              : 'Henüz eşitleme yapılmadı',
                          style: const TextStyle(
                            fontFamily: TerminalTheme.monoFont,
                            color: TerminalTheme.textSecondary,
                            fontSize: 11.5,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 12),
                  ElevatedButton.icon(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: TerminalTheme.accent,
                      foregroundColor: TerminalTheme.bg,
                      elevation: 0,
                      padding: const EdgeInsets.symmetric(vertical: 14),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(
                          TerminalTheme.radiusMd,
                        ),
                      ),
                    ),
                    onPressed: _busy ? null : _syncGoogleNow,
                    icon: const Icon(Icons.sync_rounded, size: 19),
                    label: Text(
                      _busy ? 'Eşitleniyor...' : 'Şimdi Eşitle',
                      style: const TextStyle(
                        fontWeight: FontWeight.w700,
                        fontSize: 14.5,
                      ),
                    ),
                  ),
                  const SizedBox(height: 8),
                  OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(
                      foregroundColor: TerminalTheme.danger,
                      side: BorderSide(
                        color: TerminalTheme.danger.withValues(alpha: 0.55),
                      ),
                      padding: const EdgeInsets.symmetric(vertical: 12),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(
                          TerminalTheme.radiusMd,
                        ),
                      ),
                    ),
                    onPressed: _busy ? null : _disconnectGoogle,
                    icon: const Icon(Icons.link_off_rounded, size: 18),
                    label: const Text(
                      'Bağlantıyı Kes & Yetkiyi İptal Et',
                      style: TextStyle(fontWeight: FontWeight.w600),
                    ),
                  ),
                ] else ...[
                  const _FieldLabel('GOOGLE OAUTH CLIENT ID (ZORUNLU)'),
                  const SizedBox(height: 6),
                  TextField(
                    controller: _clientIdCtrl,
                    enabled: !_busy,
                    style: const TextStyle(
                      color: TerminalTheme.textPrimary,
                      fontSize: 13.5,
                    ),
                    cursorColor: TerminalTheme.accent,
                    decoration: _inputDecoration(
                      'xxxx.apps.googleusercontent.com',
                    ),
                  ),
                  const SizedBox(height: 10),
                  const _FieldLabel('CLIENT SECRET (İSTEĞE BAĞLI)'),
                  const SizedBox(height: 6),
                  TextField(
                    controller: _clientSecretCtrl,
                    enabled: !_busy,
                    obscureText: _obscureSecret,
                    style: const TextStyle(
                      color: TerminalTheme.textPrimary,
                      fontSize: 13.5,
                    ),
                    cursorColor: TerminalTheme.accent,
                    decoration: _inputDecoration(
                      'Masaüstü istemci gerektiriyorsa girin',
                      suffixIcon: IconButton(
                        icon: Icon(
                          _obscureSecret
                              ? Icons.visibility_off_outlined
                              : Icons.visibility_outlined,
                          size: 18,
                          color: TerminalTheme.textMuted,
                        ),
                        onPressed: () =>
                            setState(() => _obscureSecret = !_obscureSecret),
                      ),
                    ),
                  ),
                  const SizedBox(height: 10),
                  const _FieldLabel('UÇTAN UCA ŞİFRELEME PAROLASI (İSTEĞE BAĞLI)'),
                  const SizedBox(height: 6),
                  TextField(
                    controller: _passphraseCtrl,
                    enabled: !_busy,
                    obscureText: _obscurePassphrase,
                    style: const TextStyle(
                      color: TerminalTheme.textPrimary,
                      fontSize: 13.5,
                    ),
                    cursorColor: TerminalTheme.accent,
                    decoration: _inputDecoration(
                      'Girerseniz veriler buluta şifreli gider',
                      suffixIcon: IconButton(
                        icon: Icon(
                          _obscurePassphrase
                              ? Icons.visibility_off_outlined
                              : Icons.visibility_outlined,
                          size: 18,
                          color: TerminalTheme.textMuted,
                        ),
                        onPressed: () => setState(
                          () => _obscurePassphrase = !_obscurePassphrase,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 12),
                  ElevatedButton.icon(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: TerminalTheme.accent,
                      foregroundColor: TerminalTheme.bg,
                      elevation: 0,
                      padding: const EdgeInsets.symmetric(vertical: 14),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(
                          TerminalTheme.radiusMd,
                        ),
                      ),
                    ),
                    onPressed: _busy ? null : _connectGoogle,
                    icon: const Icon(Icons.lock_outline_rounded, size: 18),
                    label: Text(
                      _busy ? 'Bağlanıyor...' : 'Google ile Güvenli Bağlan',
                      style: const TextStyle(
                        fontWeight: FontWeight.w700,
                        fontSize: 14.5,
                      ),
                    ),
                  ),
                  const SizedBox(height: 10),
                  InkWell(
                    borderRadius: BorderRadius.circular(10),
                    onTap: () =>
                        setState(() => _showSetupGuide = !_showSetupGuide),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 10,
                      ),
                      decoration: BoxDecoration(
                        color: TerminalTheme.bg,
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: TerminalTheme.border),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              const Icon(
                                Icons.help_outline_rounded,
                                size: 16,
                                color: TerminalTheme.info,
                              ),
                              const SizedBox(width: 8),
                              const Expanded(
                                child: Text(
                                  '1 Dakikada Güvenli Google Kurulumu',
                                  style: TextStyle(
                                    color: TerminalTheme.textPrimary,
                                    fontSize: 12.5,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                              Icon(
                                _showSetupGuide
                                    ? Icons.expand_less_rounded
                                    : Icons.expand_more_rounded,
                                color: TerminalTheme.textMuted,
                                size: 20,
                              ),
                            ],
                          ),
                          if (_showSetupGuide) ...[
                            const SizedBox(height: 8),
                            const Text(
                              '1. Google Cloud Console > APIs & Services > Google Drive API etkinleştirin.\n'
                              '2. Credentials > Create Credentials > OAuth Client ID > Desktop App seçin.\n'
                              '3. Oluşan Client ID bilgisini yukarıya yapıştırın (telefon ve PC aynı Client ID ile PKCE güvenli giriş yapar).',
                              style: TextStyle(
                                color: TerminalTheme.textSecondary,
                                fontSize: 11.5,
                                height: 1.45,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                ],
                if (_feedback != null) ...[
                  const SizedBox(height: 10),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 9,
                    ),
                    decoration: BoxDecoration(
                      color: _isError
                          ? TerminalTheme.danger.withValues(alpha: 0.12)
                          : TerminalTheme.surfaceElevated,
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                        color: _isError
                            ? TerminalTheme.danger.withValues(alpha: 0.45)
                            : TerminalTheme.border,
                      ),
                    ),
                    child: Text(
                      _feedback!,
                      style: TextStyle(
                        color: _isError
                            ? TerminalTheme.warning
                            : TerminalTheme.accent,
                        fontSize: 12,
                      ),
                    ),
                  ),
                ],
                const SizedBox(height: 16),
                const Divider(height: 1, color: TerminalTheme.border),
                const SizedBox(height: 12),
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: TerminalTheme.bg,
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: TerminalTheme.border),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      const Row(
                        children: [
                          Icon(
                            Icons.save_alt_rounded,
                            color: TerminalTheme.accent,
                            size: 16,
                          ),
                          SizedBox(width: 7),
                          Expanded(
                            child: Text(
                              'Cihaz Yedeği (Otomatik)',
                              style: TextStyle(
                                color: TerminalTheme.textPrimary,
                                fontSize: 12.5,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 5),
                      const Text(
                        'Downloads/YTM_Terminal/ytm_library_backup.json — token/şifre içermez, uygulama kaldırılsa da silinmez.',
                        style: TextStyle(
                          color: TerminalTheme.textSecondary,
                          fontSize: 11,
                          height: 1.35,
                        ),
                      ),
                      const SizedBox(height: 10),
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          OutlinedButton.icon(
                            key: const Key('device_backup_save_btn'),
                            style: OutlinedButton.styleFrom(
                              foregroundColor: TerminalTheme.accent,
                              side: const BorderSide(color: TerminalTheme.border),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 8,
                              ),
                            ),
                            onPressed: _busy
                                ? null
                                : () async {
                                    setState(() => _busy = true);
                                    try {
                                      final ok = await _c.backupLibraryNow();
                                      if (!mounted) return;
                                      setState(() {
                                        _isError = !ok;
                                        _feedback = ok
                                            ? 'Kütüphane yedeği cihaza kaydedildi.'
                                            : 'Bu platformda cihaz yedeği kullanılamıyor.';
                                      });
                                      widget.onMessage(_feedback!);
                                    } finally {
                                      if (mounted) {
                                        setState(() => _busy = false);
                                      }
                                    }
                                  },
                            icon: const Icon(Icons.backup_rounded, size: 15),
                            label: const Text(
                              'Cihaza Yedekle',
                              style: TextStyle(fontSize: 12),
                            ),
                          ),
                          OutlinedButton.icon(
                            key: const Key('device_backup_restore_btn'),
                            style: OutlinedButton.styleFrom(
                              foregroundColor: TerminalTheme.textPrimary,
                              side: const BorderSide(color: TerminalTheme.border),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 8,
                              ),
                            ),
                            onPressed: _busy
                                ? null
                                : () async {
                                    setState(() => _busy = true);
                                    try {
                                      final count =
                                          await _c.restoreLibraryFromDevice();
                                      if (!mounted) return;
                                      setState(() {
                                        _isError = false;
                                        _feedback = count > 0
                                            ? '$count öğe cihaz yedeğinden geri yüklendi.'
                                            : 'Yeni öğe bulunamadı veya yedek dosyası boş.';
                                      });
                                      widget.onMessage(_feedback!);
                                    } catch (e) {
                                      if (!mounted) return;
                                      setState(() {
                                        _isError = true;
                                        _feedback =
                                            'Geri yükleme hatası: ${PlayerController.sanitizeErrorMessage(e)}';
                                      });
                                      widget.onMessage(_feedback!);
                                    } finally {
                                      if (mounted) {
                                        setState(() => _busy = false);
                                      }
                                    }
                                  },
                            icon: const Icon(Icons.restore_rounded, size: 15),
                            label: const Text(
                              'Cihaz Yedeğinden Geri Yükle',
                              style: TextStyle(fontSize: 12),
                            ),
                          ),
                          OutlinedButton.icon(
                            key: const Key('saf_restore_btn'),
                            style: OutlinedButton.styleFrom(
                              foregroundColor: TerminalTheme.accent,
                              side: const BorderSide(color: TerminalTheme.border),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 8,
                              ),
                            ),
                            onPressed: _busy
                                ? null
                                : () async {
                                    setState(() => _busy = true);
                                    try {
                                      final count =
                                          await _c.restoreLibraryViaFilePicker();
                                      if (!mounted) return;
                                      setState(() {
                                        _isError = false;
                                        _feedback = count > 0
                                            ? '$count öğe dosyadan geri yüklendi.'
                                            : 'İptal edildi veya yeni öğe bulunamadı.';
                                      });
                                      widget.onMessage(_feedback!);
                                    } catch (e) {
                                      if (!mounted) return;
                                      setState(() {
                                        _isError = true;
                                        _feedback =
                                            'Dosya geri yükleme hatası: ${PlayerController.sanitizeErrorMessage(e)}';
                                      });
                                      widget.onMessage(_feedback!);
                                    } finally {
                                      if (mounted) {
                                        setState(() => _busy = false);
                                      }
                                    }
                                  },
                            icon: const Icon(Icons.folder_open_rounded, size: 15),
                            label: const Text(
                              'Dosyadan Seç (SAF)',
                              style: TextStyle(fontSize: 12),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 12),
                const Divider(height: 1, color: TerminalTheme.border),
                const SizedBox(height: 10),
                InkWell(
                  borderRadius: BorderRadius.circular(10),
                  onTap: () =>
                      setState(() => _showOtherMethods = !_showOtherMethods),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 6),
                    child: Row(
                      children: [
                        const Expanded(
                          child: Text(
                            'Diğer Yöntemler (Wi-Fi LAN, GitHub Gist, JSON)',
                            style: TextStyle(
                              color: TerminalTheme.textSecondary,
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        Icon(
                          _showOtherMethods
                              ? Icons.expand_less_rounded
                              : Icons.expand_more_rounded,
                          color: TerminalTheme.textMuted,
                        ),
                      ],
                    ),
                  ),
                ),
                if (_showOtherMethods) ...[
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(
                        child: _SegmentButton(
                          label: 'Wi-Fi PIN',
                          active: _otherMethodTab == 0,
                          onTap: () => setState(() => _otherMethodTab = 0),
                        ),
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: _SegmentButton(
                          label: 'GitHub Gist',
                          active: _otherMethodTab == 1,
                          onTap: () => setState(() => _otherMethodTab = 1),
                        ),
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: _SegmentButton(
                          label: 'JSON Yedek',
                          active: _otherMethodTab == 2,
                          onTap: () => setState(() => _otherMethodTab = 2),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  if (_otherMethodTab == 0) ...[
                    TextField(
                      controller: _lanAddrCtrl,
                      enabled: !_busy,
                      style: const TextStyle(color: TerminalTheme.textPrimary),
                      cursorColor: TerminalTheme.accent,
                      decoration: _inputDecoration(
                        'PC Adresi (örn: 192.168.1.42:8765)',
                      ),
                    ),
                    const SizedBox(height: 8),
                    TextField(
                      controller: _lanPinCtrl,
                      enabled: !_busy,
                      keyboardType: TextInputType.number,
                      style: const TextStyle(color: TerminalTheme.textPrimary),
                      cursorColor: TerminalTheme.accent,
                      decoration: _inputDecoration('4 haneli PIN'),
                    ),
                    const SizedBox(height: 8),
                    OutlinedButton(
                      style: OutlinedButton.styleFrom(
                        foregroundColor: TerminalTheme.accent,
                        side: const BorderSide(color: TerminalTheme.border),
                      ),
                      onPressed: _busy ? null : _runLanSync,
                      child: const Text('Wi-Fi ile Eşitle'),
                    ),
                  ] else if (_otherMethodTab == 1) ...[
                    TextField(
                      controller: _gistTokenCtrl,
                      enabled: !_busy,
                      obscureText: true,
                      style: const TextStyle(color: TerminalTheme.textPrimary),
                      cursorColor: TerminalTheme.accent,
                      decoration: _inputDecoration(
                        _hasSavedGithubToken
                            ? 'Kaydedildi (••••••••) — değiştirmek için girin'
                            : 'ghp_... (Sadece gist yetkili)',
                      ),
                    ),
                    const SizedBox(height: 8),
                    OutlinedButton(
                      style: OutlinedButton.styleFrom(
                        foregroundColor: TerminalTheme.accent,
                        side: const BorderSide(color: TerminalTheme.border),
                      ),
                      onPressed: _busy ? null : _runGistSync,
                      child: const Text('GitHub Gist ile Eşitle'),
                    ),
                  ] else ...[
                    Row(
                      children: [
                        Expanded(
                          child: OutlinedButton.icon(
                            style: OutlinedButton.styleFrom(
                              foregroundColor: TerminalTheme.textPrimary,
                              side: const BorderSide(color: TerminalTheme.border),
                            ),
                            onPressed: _busy
                                ? null
                                : () async {
                                    final jsonStr = await _c.exportSyncJson();
                                    await Clipboard.setData(
                                      ClipboardData(text: jsonStr),
                                    );
                                    widget.onMessage('Yedek panoya kopyalandı');
                                  },
                            icon: const Icon(Icons.copy_rounded, size: 16),
                            label: const Text('JSON Kopyala'),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: OutlinedButton.icon(
                            style: OutlinedButton.styleFrom(
                              foregroundColor: TerminalTheme.textPrimary,
                              side: const BorderSide(color: TerminalTheme.border),
                            ),
                            onPressed: _busy
                                ? null
                                : () async {
                                    final clip = await Clipboard.getData(
                                      Clipboard.kTextPlain,
                                    );
                                    final text = clip?.text?.trim() ?? '';
                                    if (text.isEmpty) {
                                      widget.onMessage('Panoda veri bulunamadı');
                                      return;
                                    }
                                    try {
                                      await _c.importSyncJson(text);
                                      widget.onMessage('Panodan içe aktarıldı');
                                    } catch (e) {
                                      widget.onMessage(
                                        'İçe aktarma hatası: ${PlayerController.sanitizeErrorMessage(e)}',
                                      );
                                    }
                                  },
                            icon: const Icon(Icons.paste_rounded, size: 16),
                            label: const Text('JSON Yapıştır'),
                          ),
                        ),
                      ],
                    ),
                  ],
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  static Widget _securityBullet(String text) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Padding(
          padding: EdgeInsets.only(top: 2),
          child: Icon(
            Icons.check_circle_outline_rounded,
            size: 13,
            color: TerminalTheme.accent,
          ),
        ),
        const SizedBox(width: 6),
        Expanded(
          child: Text(
            text,
            style: const TextStyle(
              color: TerminalTheme.textPrimary,
              fontSize: 11.5,
              height: 1.35,
            ),
          ),
        ),
      ],
    );
  }
}

Future<bool> _confirmSignatureMismatchIfNeeded({
  required BuildContext context,
  required UpdateService updateService,
  required String apkPath,
  required Future<bool> Function() onBackupNow,
}) async {
  final sigCheck = await updateService.checkApkSignatureMatch(apkPath);
  if (sigCheck.matches != false) {
    return true;
  }
  if (!context.mounted) return false;
  final certDetail =
      (sigCheck.installedCert != null || sigCheck.apkCert != null)
          ? '\n\nMevcut imza: ${sigCheck.installedCert ?? "-"}\n'
              'Yeni APK imzası: ${sigCheck.apkCert ?? "-"}'
          : '';
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      backgroundColor: TerminalTheme.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(TerminalTheme.radiusLg),
        side: const BorderSide(color: TerminalTheme.warning),
      ),
      title: const Row(
        children: [
          Icon(
            Icons.key_off_rounded,
            color: TerminalTheme.warning,
            size: 20,
          ),
          SizedBox(width: 8),
          Expanded(
            child: Text(
              'Farklı İmza Anahtarı',
              style: TextStyle(
                color: TerminalTheme.textPrimary,
                fontSize: 15.5,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
        ],
      ),
      content: Text(
        'Farklı imza anahtarı tespit edildi! Güncellemek için eski uygulamayı '
        'kaldırmanız gerekebilir. Verileriniz cihaz yedeğine kaydedildi — '
        'kurulumdan sonra tek dokunuşla geri yükleyebilirsiniz.$certDetail',
        style: const TextStyle(
          color: TerminalTheme.textSecondary,
          fontSize: 12.5,
          height: 1.45,
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(ctx).pop(false),
          child: const Text(
            'İptal',
            style: TextStyle(color: TerminalTheme.textSecondary),
          ),
        ),
        ElevatedButton(
          key: const Key('sig_mismatch_backup_continue_btn'),
          style: ElevatedButton.styleFrom(
            backgroundColor: TerminalTheme.accent,
            foregroundColor: TerminalTheme.bg,
            elevation: 0,
            shape: const StadiumBorder(),
          ),
          onPressed: () => Navigator.of(ctx).pop(true),
          child: const Text(
            'Şimdi Yedekle & Devam Et',
            style: TextStyle(fontWeight: FontWeight.w700, fontSize: 12.5),
          ),
        ),
      ],
    ),
  );
  if (confirmed != true) return false;
  await onBackupNow();
  return true;
}

class _FieldLabel extends StatelessWidget {
  final String text;

  const _FieldLabel(this.text);

  @override
  Widget build(BuildContext context) {
    return Text(
      text,
      style: const TextStyle(
        fontFamily: TerminalTheme.monoFont,
        color: TerminalTheme.textSecondary,
        fontSize: 10.5,
        fontWeight: FontWeight.w700,
        letterSpacing: 0.4,
      ),
    );
  }
}

String _formatCacheBytes(int bytes) {
  if (bytes <= 0) return '0 MB';
  final mb = bytes / (1024 * 1024);
  if (mb < 1) return '< 1 MB';
  if (mb >= 1024) {
    return '${(mb / 1024).toStringAsFixed(1)} GB';
  }
  return '${mb.round()} MB';
}

String _formatCacheLimitMb(int maxMb) {
  if (maxMb <= 0) return 'Kapalı';
  if (maxMb >= 1024 && maxMb % 1024 == 0) {
    return '${maxMb ~/ 1024} GB';
  }
  return '$maxMb MB';
}

class _SponsorBlockSkipPill extends StatelessWidget {
  final Key pillKey;
  final Key skipButtonKey;
  final Key dismissButtonKey;
  final PlayerController controller;
  final bool compact;

  const _SponsorBlockSkipPill({
    required this.pillKey,
    required this.skipButtonKey,
    required this.dismissButtonKey,
    required this.controller,
    required this.compact,
  });

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<SkipSegment?>(
      valueListenable: controller.activeSkipSegment,
      builder: (context, seg, _) {
        if (seg == null) return const SizedBox.shrink();
        return Container(
          key: pillKey,
          margin: compact
              ? const EdgeInsets.fromLTRB(8, 6, 8, 2)
              : const EdgeInsets.only(bottom: 10),
          padding: EdgeInsets.symmetric(
            horizontal: compact ? 10 : 12,
            vertical: compact ? 6 : 8,
          ),
          decoration: BoxDecoration(
            color: TerminalTheme.accentDim,
            borderRadius: BorderRadius.circular(TerminalTheme.radiusPill),
            border: Border.all(
              color: TerminalTheme.accent.withValues(alpha: 0.55),
            ),
          ),
          child: Row(
            children: [
              const Icon(
                Icons.fast_forward_rounded,
                size: 16,
                color: TerminalTheme.accent,
              ),
              const SizedBox(width: 7),
              Expanded(
                child: Text(
                  seg.displayLabel,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: TerminalTheme.textPrimary,
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              const SizedBox(width: 6),
              TextButton(
                key: skipButtonKey,
                style: TextButton.styleFrom(
                  backgroundColor: TerminalTheme.accent,
                  foregroundColor: TerminalTheme.bg,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 5,
                  ),
                  minimumSize: Size.zero,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  shape: const StadiumBorder(),
                ),
                onPressed: () {
                  HapticFeedback.selectionClick();
                  controller.skipActiveSegment();
                },
                child: const Text(
                  'Atla',
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
              const SizedBox(width: 4),
              IconButton(
                key: dismissButtonKey,
                tooltip: 'Kapat',
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(
                  minWidth: 26,
                  minHeight: 26,
                ),
                iconSize: 16,
                color: TerminalTheme.textSecondary,
                onPressed: () {
                  HapticFeedback.selectionClick();
                  controller.dismissActiveSegment();
                },
                icon: const Icon(Icons.close_rounded),
              ),
            ],
          ),
        );
      },
    );
  }
}

Future<void> _showLyricsSheet(
  BuildContext context,
  PlayerController controller,
) async {
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: TerminalTheme.bg,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      side: BorderSide(color: TerminalTheme.border),
    ),
    builder: (ctx) => _LyricsSheet(controller: controller),
  );
}

class _LyricsSheet extends StatefulWidget {
  final PlayerController controller;

  const _LyricsSheet({required this.controller});

  @override
  State<_LyricsSheet> createState() => _LyricsSheetState();
}

class _LyricsSheetState extends State<_LyricsSheet> {
  final ScrollController _scrollController = ScrollController();
  bool _loading = true;
  String? _error;
  LyricsResult? _result;
  int _lastActiveIdx = -1;
  bool _userDragging = false;
  final Map<int, GlobalKey> _lineKeys = <int, GlobalKey>{};

  PlayerController get _c => widget.controller;

  @override
  void initState() {
    super.initState();
    _loadLyrics();
  }

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  Future<void> _loadLyrics({bool forceRefresh = false}) async {
    setState(() {
      _loading = true;
      _error = null;
      _lastActiveIdx = -1;
      _lineKeys.clear();
    });
    try {
      final res = await _c.fetchCurrentLyrics(forceRefresh: forceRefresh);
      if (!mounted) return;
      setState(() {
        _result = res;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = PlayerController.sanitizeErrorMessage(
          e,
          fallback: 'Şarkı sözleri alınamadı',
        );
        _loading = false;
      });
    }
  }

  void _maybeScrollToLine(int idx) {
    if (idx < 0 || idx == _lastActiveIdx || _userDragging) return;
    _lastActiveIdx = idx;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _userDragging) return;
      final ctx = _lineKeys[idx]?.currentContext;
      if (ctx != null) {
        Scrollable.ensureVisible(
          ctx,
          alignment: 0.35,
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeOutCubic,
        );
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final track = _c.currentTrack;
    final sheetHeight = MediaQuery.of(context).size.height * 0.78;
    final res = _result;
    final badgeText = res == null || res.isEmpty
        ? null
        : res.isSynced
            ? 'SENKRON'
            : 'DÜZ METİN';

    return SafeArea(
      child: Container(
        key: const Key('lyrics_modal_sheet'),
        color: TerminalTheme.bg,
        height: sheetHeight,
        padding: const EdgeInsets.fromLTRB(16, 10, 16, 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const _SheetHandle(),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        track?.title ?? 'Şarkı Sözleri',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: TerminalTheme.textPrimary,
                          fontSize: 15.5,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        track?.artist ?? '',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: TerminalTheme.textSecondary,
                          fontSize: 12,
                        ),
                      ),
                    ],
                  ),
                ),
                if (badgeText != null) ...[
                  const SizedBox(width: 6),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 3,
                    ),
                    decoration: BoxDecoration(
                      color: TerminalTheme.accentDim,
                      borderRadius: BorderRadius.circular(
                        TerminalTheme.radiusPill,
                      ),
                      border: Border.all(
                        color: TerminalTheme.accent.withValues(alpha: 0.45),
                      ),
                    ),
                    child: Text(
                      badgeText,
                      style: const TextStyle(
                        fontFamily: TerminalTheme.monoFont,
                        color: TerminalTheme.accent,
                        fontSize: 10,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ],
                IconButton(
                  tooltip: 'Yenile',
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(
                    minWidth: 34,
                    minHeight: 34,
                  ),
                  onPressed:
                      _loading ? null : () => _loadLyrics(forceRefresh: true),
                  icon: const Icon(
                    Icons.refresh_rounded,
                    color: TerminalTheme.textSecondary,
                    size: 20,
                  ),
                ),
                IconButton(
                  tooltip: 'Kapat',
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(
                    minWidth: 34,
                    minHeight: 34,
                  ),
                  onPressed: () => Navigator.of(context).pop(),
                  icon: const Icon(
                    Icons.close_rounded,
                    color: TerminalTheme.textSecondary,
                    size: 22,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            const Divider(height: 1, color: TerminalTheme.border),
            const SizedBox(height: 12),
            Expanded(
              child: _loading
                  ? const _LoadingState(label: 'Şarkı sözleri aranıyor...')
                  : _error != null
                      ? _EmptyState(
                          icon: Icons.error_outline_rounded,
                          title: 'Şarkı sözleri yüklenemedi',
                          subtitle: _error!,
                          actionLabel: 'Tekrar Dene',
                          onAction: () => _loadLyrics(forceRefresh: true),
                        )
                      : (res == null || res.isEmpty)
                          ? const _EmptyState(
                              key: Key('lyrics_empty_state'),
                              icon: Icons.lyrics_outlined,
                              title: 'Şarkı sözü bulunamadı',
                              subtitle:
                                  'Bu parça için LRCLIB veritabanında eşleşen söz bulunamadı.',
                            )
                          : res.isSynced
                              ? NotificationListener<ScrollNotification>(
                                  onNotification: (n) {
                                    if (n is ScrollStartNotification &&
                                        n.dragDetails != null) {
                                      _userDragging = true;
                                    } else if (n is ScrollEndNotification) {
                                      _userDragging = false;
                                    }
                                    return false;
                                  },
                                  child: ValueListenableBuilder<Duration>(
                                    valueListenable: _c.positionListenable,
                                    builder: (context, pos, _) {
                                      final activeIdx =
                                          LyricsService.activeLineIndex(
                                        res.syncedLines,
                                        pos,
                                      );
                                      _maybeScrollToLine(activeIdx);
                                      return ListView.builder(
                                        controller: _scrollController,
                                        padding: const EdgeInsets.symmetric(
                                          vertical: 12,
                                        ),
                                        itemCount: res.syncedLines.length,
                                        itemBuilder: (context, idx) {
                                          final line = res.syncedLines[idx];
                                          final isActive = idx == activeIdx;
                                          final isPast = activeIdx >= 0 &&
                                              idx < activeIdx;
                                          final lineKey = _lineKeys.putIfAbsent(
                                            idx,
                                            () => GlobalKey(),
                                          );
                                          return InkWell(
                                            key: lineKey,
                                            borderRadius:
                                                BorderRadius.circular(6),
                                            onTap: () => _c.seek(line.time),
                                            child: Container(
                                              key: Key('lyric_line_$idx'),
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                horizontal: 10,
                                                vertical: 8,
                                              ),
                                              margin: const EdgeInsets.only(
                                                bottom: 4,
                                              ),
                                              decoration: BoxDecoration(
                                                color: isActive
                                                    ? TerminalTheme.accentDim
                                                    : Colors.transparent,
                                                borderRadius:
                                                    BorderRadius.circular(6),
                                                border: Border(
                                                  left: BorderSide(
                                                    color: isActive
                                                        ? TerminalTheme.accent
                                                        : Colors.transparent,
                                                    width: 2.5,
                                                  ),
                                                ),
                                              ),
                                              child: Row(
                                                crossAxisAlignment:
                                                    CrossAxisAlignment.start,
                                                children: [
                                                  SizedBox(
                                                    width: 44,
                                                    child: Text(
                                                      _formatClock(
                                                        line.time.inSeconds,
                                                      ),
                                                      style: TextStyle(
                                                        fontFamily:
                                                            TerminalTheme
                                                                .monoFont,
                                                        fontSize: 11,
                                                        color: isActive
                                                            ? TerminalTheme
                                                                .accent
                                                            : TerminalTheme
                                                                .textMuted,
                                                      ),
                                                    ),
                                                  ),
                                                  const SizedBox(width: 8),
                                                  Expanded(
                                                    child: Text(
                                                      line.text,
                                                      style: TextStyle(
                                                        fontFamily:
                                                            TerminalTheme
                                                                .monoFont,
                                                        fontSize: isActive
                                                            ? 14.5
                                                            : 13.5,
                                                        fontWeight: isActive
                                                            ? FontWeight.w700
                                                            : FontWeight.w400,
                                                        height: 1.4,
                                                        color: isActive
                                                            ? TerminalTheme
                                                                .accent
                                                            : isPast
                                                                ? TerminalTheme
                                                                    .textMuted
                                                                : TerminalTheme
                                                                    .textSecondary,
                                                      ),
                                                    ),
                                                  ),
                                                ],
                                              ),
                                            ),
                                          );
                                        },
                                      );
                                    },
                                  ),
                                )
                              : SingleChildScrollView(
                                  key: const Key('lyrics_plain_view'),
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 6,
                                    vertical: 8,
                                  ),
                                  child: Text(
                                    res.plainLyrics ?? '',
                                    style: const TextStyle(
                                      fontFamily: TerminalTheme.monoFont,
                                      color: TerminalTheme.textPrimary,
                                      fontSize: 13.5,
                                      height: 1.65,
                                    ),
                                  ),
                                ),
            ),
          ],
        ),
      ),
    );
  }
}

class _UpdateDialog extends StatefulWidget {
  final UpdateService updateService;
  final String initialRepo;
  final String initialDirectUrl;
  final UpdateInfo? initialUpdate;
  final bool initialAutoCheck;
  final bool initialAutoDownload;
  final String? initialCachedApkPath;
  final String? initialCachedApkVersion;
  final String? initialCachedApkSha256;
  final Future<void> Function(String repo) onSaveRepo;
  final Future<void> Function(String url) onSaveDirectUrl;
  final Future<void> Function(bool enabled)? onSaveAutoCheck;
  final Future<void> Function(bool enabled)? onSaveAutoDownload;
  final void Function(UpdateInfo info)? onUpdateFound;
  final Future<void> Function(String path, String version, String sha256)?
      onApkCached;
  final Future<void> Function()? onCacheInvalidated;
  final Future<bool> Function()? onBackupLibraryNow;

  const _UpdateDialog({
    required this.updateService,
    required this.initialRepo,
    required this.initialDirectUrl,
    this.initialUpdate,
    this.initialAutoCheck = true,
    this.initialAutoDownload = true,
    this.initialCachedApkPath,
    this.initialCachedApkVersion,
    this.initialCachedApkSha256,
    required this.onSaveRepo,
    required this.onSaveDirectUrl,
    this.onSaveAutoCheck,
    this.onSaveAutoDownload,
    this.onUpdateFound,
    this.onApkCached,
    this.onCacheInvalidated,
    this.onBackupLibraryNow,
  });

  @override
  State<_UpdateDialog> createState() => _UpdateDialogState();
}

class _UpdateDialogState extends State<_UpdateDialog> {
  late final TextEditingController _repoCtrl;
  late final TextEditingController _directUrlCtrl;
  final TextEditingController _sha256Ctrl = TextEditingController();

  int _mode = 0; // 0: GitHub Releases, 1: Doğrudan APK
  String _deviceAbi = 'arm64-v8a';
  bool _checking = false;
  bool _downloading = false;
  bool _showGuide = false;
  bool _showAdvancedRepo = false;
  bool _autoCheck = true;
  bool _autoDownload = true;
  bool _cachedReady = false;
  String? _cachedApkPath;
  double _progress = 0.0;
  UpdateInfo? _updateInfo;
  String? _statusText;
  String? _errorText;

  bool get _hasCustomRepo {
    final active = _repoCtrl.text.trim();
    return active.isNotEmpty && active != UpdateService.defaultGithubRepo;
  }

  @override
  void initState() {
    super.initState();
    final trimmedInitial = widget.initialRepo.trim();
    final isCustom = trimmedInitial.isNotEmpty &&
        trimmedInitial != UpdateService.defaultGithubRepo;
    _repoCtrl = TextEditingController(
      text: isCustom ? trimmedInitial : UpdateService.defaultGithubRepo,
    );
    _showAdvancedRepo = isCustom;
    _directUrlCtrl = TextEditingController(text: widget.initialDirectUrl);
    _autoCheck = widget.initialAutoCheck;
    _autoDownload = widget.initialAutoDownload;
    _updateInfo = widget.initialUpdate;
    _cachedApkPath = widget.initialCachedApkPath;
    if (_updateInfo?.hasUpdate == true) {
      _statusText = 'Yeni sürüm hazır: v${_updateInfo!.latestVersion}';
    } else if (_updateInfo != null && !_updateInfo!.hasUpdate) {
      _statusText = 'Güncel (v${_updateInfo!.latestVersion})';
    }
    _loadDeviceAbi();
    _verifyInitialCachedApk();
  }

  Future<void> _verifyInitialCachedApk() async {
    final info = _updateInfo;
    if (info == null || !info.hasUpdate) return;
    final verified = await widget.updateService.getVerifiedCachedApkPath(
      filePath: widget.initialCachedApkPath,
      cachedVersion: widget.initialCachedApkVersion,
      cachedSha256: widget.initialCachedApkSha256,
      latestInfo: info,
    );
    if (!mounted) return;
    if (verified != null) {
      setState(() {
        _cachedApkPath = verified;
        _cachedReady = true;
        _statusText = 'Kuruluma hazır (v${info.latestVersion} • SHA-256 doğrulandı)';
      });
    } else if ((widget.initialCachedApkPath ?? '').isNotEmpty) {
      setState(() {
        _cachedApkPath = null;
        _cachedReady = false;
      });
      await widget.onCacheInvalidated?.call();
    }
  }

  Future<void> _loadDeviceAbi() async {
    try {
      final abi = await widget.updateService.getDeviceAbi();
      if (mounted && abi.isNotEmpty) {
        setState(() => _deviceAbi = abi);
      }
    } catch (_) {}
  }

  @override
  void dispose() {
    _repoCtrl.dispose();
    _directUrlCtrl.dispose();
    _sha256Ctrl.dispose();
    super.dispose();
  }

  Future<void> _checkUpdates() async {
    final rawRepo = _repoCtrl.text.trim();
    final repo = UpdateService.resolveGithubRepo(rawRepo);
    if (rawRepo.isEmpty) {
      _repoCtrl.text = repo;
    }
    setState(() {
      _checking = true;
      _errorText = null;
      _statusText = 'Kontrol ediliyor...';
    });
    try {
      final prefToSave =
          repo == UpdateService.defaultGithubRepo ? '' : repo;
      await widget.onSaveRepo(prefToSave);
      final info = await widget.updateService.checkLatestRelease(
        repo,
        preferredAbi: _deviceAbi,
      );
      widget.onUpdateFound?.call(info);
      String? verifiedPath;
      if (info.hasUpdate) {
        verifiedPath = await widget.updateService.getVerifiedCachedApkPath(
          filePath: _cachedApkPath ?? widget.initialCachedApkPath,
          cachedVersion: widget.initialCachedApkVersion ??
              (_cachedReady ? _updateInfo?.latestVersion : null),
          cachedSha256: widget.initialCachedApkSha256 ??
              (_cachedReady ? _updateInfo?.expectedSha256 : null),
          latestInfo: info,
        );
      }
      if (!mounted) return;
      setState(() {
        _updateInfo = info;
        _cachedApkPath = verifiedPath;
        _cachedReady = verifiedPath != null;
        _statusText = info.hasUpdate
            ? (verifiedPath != null
                ? 'Kuruluma hazır (v${info.latestVersion} • SHA-256 doğrulandı)'
                : 'Yeni sürüm mevcut: v${info.latestVersion}')
            : 'Güncel (v${info.latestVersion})';
      });
    } catch (e) {
      if (!mounted) return;
      setState(
        () => _errorText =
            'Kontrol hatası: ${PlayerController.sanitizeErrorMessage(e)}',
      );
    } finally {
      if (mounted) {
        setState(() => _checking = false);
      }
    }
  }

  Future<bool> _confirmUnverifiedInstall({
    required String url,
    required bool isGithubRelease,
  }) async {
    final isPlainHttp = url.trim().toLowerCase().startsWith('http://');
    final bodyText = isGithubRelease
        ? 'Bu GitHub sürümü için SHA-256 doğrulama özeti bulunamadı. '
            'Doğrulanmamış APK yüklemek güvenlik riski taşır.'
        : isPlainHttp
            ? 'Şifresiz HTTP bağlantısı üzerinden ve SHA-256 özeti olmadan APK yüklemek üzeresiniz. '
                'Dosyanın değiştirilmediği doğrulanamaz.'
            : 'Bu APK bağlantısı için SHA-256 doğrulama özeti girilmedi. '
                'Dosya bütünlüğü doğrulanmadan yükleme yapmak güvenlik riski taşır.';
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: TerminalTheme.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(TerminalTheme.radiusLg),
          side: const BorderSide(color: TerminalTheme.danger),
        ),
        title: const Row(
          children: [
            Icon(
              Icons.warning_amber_rounded,
              color: TerminalTheme.danger,
              size: 20,
            ),
            SizedBox(width: 8),
            Expanded(
              child: Text(
                'Doğrulanmamış APK Uyarısı',
                style: TextStyle(
                  color: TerminalTheme.textPrimary,
                  fontSize: 15.5,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          ],
        ),
        content: Text(
          '$bodyText\n\nDevam etmek istiyor musunuz?',
          style: const TextStyle(
            color: TerminalTheme.textSecondary,
            fontSize: 12.5,
            height: 1.4,
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text(
              'İptal',
              style: TextStyle(color: TerminalTheme.textSecondary),
            ),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text(
              'Riski Kabul Et ve Yükle',
              style: TextStyle(
                color: TerminalTheme.danger,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
        ],
      ),
    );
    return confirmed == true;
  }

  Future<void> _installFromGithub() async {
    final info = _updateInfo;
    final url = info?.downloadUrl;
    if (info == null || url == null || url.isEmpty) return;

    final hasSha = UpdateService.hasValidSha256(info);

    // If a SHA-256-verified APK is already cached for this version, install
    // immediately without re-downloading.
    if (_cachedReady && hasSha && _cachedApkPath != null) {
      final verifiedPath = await widget.updateService.getVerifiedCachedApkPath(
        filePath: _cachedApkPath,
        cachedVersion: info.latestVersion,
        cachedSha256: info.expectedSha256,
        latestInfo: info,
      );
      if (verifiedPath != null) {
        try {
          if (!mounted) return;
          final canProceed = await _confirmSignatureMismatchIfNeeded(
            context: context,
            updateService: widget.updateService,
            apkPath: verifiedPath,
            onBackupNow: () async =>
                (await widget.onBackupLibraryNow?.call()) ?? false,
          );
          if (!canProceed || !mounted) return;
          await widget.updateService.installApk(
            verifiedPath,
            expectedSha256: info.expectedSha256,
          );
          if (!mounted) return;
          setState(() {
            _statusText =
                'Android kurulum ekranı açıldı (güvenlik için 1 dokunuşla onaylayın).';
            _errorText = null;
          });
          return;
        } catch (e) {
          if (!mounted) return;
          setState(() {
            _errorText =
                'Kurulum hatası: ${PlayerController.sanitizeErrorMessage(e)}';
          });
          return;
        }
      }
      if (!mounted) return;
      setState(() {
        _cachedReady = false;
        _cachedApkPath = null;
      });
      await widget.onCacheInvalidated?.call();
    }

    if (!hasSha) {
      final confirmed = await _confirmUnverifiedInstall(
        url: url,
        isGithubRelease: true,
      );
      if (!confirmed || !mounted) return;
    }

    setState(() {
      _downloading = true;
      _progress = 0.0;
      _errorText = null;
      _statusText = hasSha
          ? 'İndiriliyor %0 (SHA-256 doğrulamalı)...'
          : 'Doğrulanmamış APK indiriliyor...';
    });
    try {
      final path = hasSha
          ? await widget.updateService.downloadVerifiedUpdate(
              info,
              onProgress: (p) {
                if (mounted) {
                  setState(() {
                    _progress = p.clamp(0.0, 1.0);
                    _statusText = 'İndiriliyor %${(_progress * 100).round()}';
                  });
                }
              },
            )
          : await widget.updateService.downloadApk(
              url,
              onProgress: (p) {
                if (mounted) {
                  setState(() {
                    _progress = p.clamp(0.0, 1.0);
                    _statusText = 'İndiriliyor %${(_progress * 100).round()}';
                  });
                }
              },
              expectedSha256: info.expectedSha256,
              fileName: info.assetName,
              allowUnverified: true,
            );
      if (hasSha && info.expectedSha256 != null) {
        final sha = UpdateService.extractSha256FromDigest(info.expectedSha256);
        if (sha != null) {
          await widget.onApkCached?.call(path, info.latestVersion, sha);
          if (mounted) {
            setState(() {
              _cachedApkPath = path;
              _cachedReady = true;
            });
          }
        }
      }
      if (!mounted) return;
      final canProceed = await _confirmSignatureMismatchIfNeeded(
        context: context,
        updateService: widget.updateService,
        apkPath: path,
        onBackupNow: () async =>
            (await widget.onBackupLibraryNow?.call()) ?? false,
      );
      if (!canProceed || !mounted) {
        if (mounted) {
          setState(() {
            _downloading = false;
            _statusText = 'Kurulum iptal edildi.';
          });
        }
        return;
      }
      setState(() {
        _statusText = hasSha
            ? 'SHA-256 doğrulandı • Android yükleyici açılıyor...'
            : 'Android yükleyici açılıyor...';
      });
      await widget.updateService.installApk(
        path,
        expectedSha256: info.expectedSha256,
      );
      if (!mounted) return;
      setState(() {
        _downloading = false;
        _statusText =
            'Android kurulum ekranı açıldı (güvenlik için 1 dokunuşla onaylayın).';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _downloading = false;
        _errorText =
            'İndirme/kurulum hatası: ${PlayerController.sanitizeErrorMessage(e)}';
      });
    }
  }

  Future<void> _installFromDirectUrl() async {
    final url = _directUrlCtrl.text.trim();
    if (url.isEmpty) {
      setState(() => _errorText = 'Lütfen geçerli bir APK bağlantısı girin.');
      return;
    }
    final expectedHash = _sha256Ctrl.text.trim();
    final isUnverified = expectedHash.isEmpty;
    if (isUnverified) {
      final confirmed = await _confirmUnverifiedInstall(
        url: url,
        isGithubRelease: false,
      );
      if (!confirmed || !mounted) return;
    }

    setState(() {
      _downloading = true;
      _progress = 0.0;
      _errorText = null;
      _statusText = isUnverified
          ? 'Doğrulanmamış APK indiriliyor...'
          : 'Doğrudan APK indiriliyor ve SHA-256 doğrulanacak...';
    });
    try {
      await widget.onSaveDirectUrl(url);
      final path = await widget.updateService.downloadFromDirectUrl(
        url,
        onProgress: (p) {
          if (mounted) {
            setState(() => _progress = p.clamp(0.0, 1.0));
          }
        },
        expectedSha256: isUnverified ? null : expectedHash,
        allowUnverified: isUnverified,
      );
      if (!mounted) return;
      final canProceed = await _confirmSignatureMismatchIfNeeded(
        context: context,
        updateService: widget.updateService,
        apkPath: path,
        onBackupNow: () async =>
            (await widget.onBackupLibraryNow?.call()) ?? false,
      );
      if (!canProceed || !mounted) {
        if (mounted) {
          setState(() {
            _downloading = false;
            _statusText = 'Kurulum iptal edildi.';
          });
        }
        return;
      }
      setState(() {
        _statusText = isUnverified
            ? 'Yükleyici başlatılıyor...'
            : 'SHA-256 doğrulandı • Yükleyici başlatılıyor...';
      });
      await widget.updateService.installApk(
        path,
        expectedSha256: isUnverified ? null : expectedHash,
      );
      if (!mounted) return;
      setState(() {
        _downloading = false;
        _statusText = 'Android kurulum ekranı açıldı.';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _downloading = false;
        _errorText =
            'Doğrudan APK hatası: ${PlayerController.sanitizeErrorMessage(e)}';
      });
    }
  }

  String _formatFileSize(int? bytes) {
    if (bytes == null || bytes <= 0) return '';
    final mb = bytes / (1024 * 1024);
    return '${mb.toStringAsFixed(1)} MB';
  }

  @override
  Widget build(BuildContext context) {
    final info = _updateInfo;
    return AlertDialog(
      backgroundColor: TerminalTheme.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(TerminalTheme.radiusLg),
        side: const BorderSide(color: TerminalTheme.border),
      ),
      titlePadding: const EdgeInsets.fromLTRB(18, 16, 18, 8),
      contentPadding: const EdgeInsets.fromLTRB(18, 6, 18, 10),
      title: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'Uygulama Güncelleme',
            style: TextStyle(
              color: TerminalTheme.textPrimary,
              fontSize: 16.5,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            runSpacing: 4,
            children: [
              _monoPill(
                'v${UpdateService.appVersionFull}',
                TerminalTheme.accent,
              ),
              _monoPill(_deviceAbi, TerminalTheme.textSecondary),
              if (_cachedReady && info?.hasUpdate == true)
                _monoPill('Kuruluma hazır', TerminalTheme.accent)
              else if (_downloading)
                _monoPill(
                  'İndiriliyor %${(_progress * 100).round()}',
                  TerminalTheme.info,
                )
              else if (info != null && !info.hasUpdate)
                _monoPill('Güncel', TerminalTheme.textSecondary),
            ],
          ),
        ],
      ),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (info != null && info.hasUpdate) ...[
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: TerminalTheme.accentDim,
                  borderRadius: BorderRadius.circular(TerminalTheme.radiusMd),
                  border: Border.all(
                    color: TerminalTheme.accent.withValues(alpha: 0.55),
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        const Icon(
                          Icons.new_releases_rounded,
                          color: TerminalTheme.accent,
                          size: 18,
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            'Yeni Sürüm: v${info.latestVersion}',
                            style: const TextStyle(
                              color: TerminalTheme.accent,
                              fontWeight: FontWeight.w700,
                              fontSize: 13.5,
                            ),
                          ),
                        ),
                        if (info.fileSizeBytes != null)
                          Text(
                            _formatFileSize(info.fileSizeBytes),
                            style: const TextStyle(
                              fontFamily: TerminalTheme.monoFont,
                              color: TerminalTheme.textSecondary,
                              fontSize: 11,
                            ),
                          ),
                      ],
                    ),
                    if (info.expectedSha256 != null) ...[
                      const SizedBox(height: 4),
                      const Row(
                        children: [
                          Icon(
                            Icons.verified_outlined,
                            size: 13,
                            color: TerminalTheme.accent,
                          ),
                          SizedBox(width: 5),
                          Expanded(
                            child: Text(
                              'SHA-256 bütünlük doğrulaması aktif',
                              style: TextStyle(
                                color: TerminalTheme.textPrimary,
                                fontSize: 11,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                    if (_cachedReady) ...[
                      const SizedBox(height: 4),
                      const Text(
                        'APK önbellekte hazır • Tekrar indirmeden kurulur. Android güvenliği için sistem kurulum ekranında 1 dokunuşla onay gerekir.',
                        style: TextStyle(
                          color: TerminalTheme.textSecondary,
                          fontSize: 11,
                          height: 1.3,
                        ),
                      ),
                    ],
                    if (info.releaseNotes.isNotEmpty) ...[
                      const SizedBox(height: 8),
                      Container(
                        constraints: const BoxConstraints(maxHeight: 110),
                        padding: const EdgeInsets.all(8),
                        decoration: BoxDecoration(
                          color: TerminalTheme.bg.withValues(alpha: 0.75),
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(color: TerminalTheme.border),
                        ),
                        child: SingleChildScrollView(
                          child: Text(
                            info.releaseNotes,
                            style: const TextStyle(
                              color: TerminalTheme.textSecondary,
                              fontSize: 11.5,
                              height: 1.35,
                            ),
                          ),
                        ),
                      ),
                    ],
                    const SizedBox(height: 10),
                    if (info.downloadUrl != null)
                      ElevatedButton.icon(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: TerminalTheme.accent,
                          foregroundColor: TerminalTheme.bg,
                          elevation: 0,
                          padding: const EdgeInsets.symmetric(vertical: 12),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(10),
                          ),
                        ),
                        onPressed: _downloading ? null : _installFromGithub,
                        icon: Icon(
                          _cachedReady
                              ? Icons.install_mobile_rounded
                              : Icons.system_update_rounded,
                          size: 18,
                        ),
                        label: Text(
                          _downloading
                              ? 'İndiriliyor %${(_progress * 100).round()}'
                              : _cachedReady
                                  ? 'Kur (v${info.latestVersion})'
                                  : 'Tek Dokunuşla Güncelle (v${info.latestVersion})',
                          style: const TextStyle(fontWeight: FontWeight.w700),
                        ),
                      )
                    else
                      const Text(
                        'Bu sürümde uygun APK dosyası bulunamadı.',
                        style: TextStyle(
                          color: TerminalTheme.warning,
                          fontSize: 12,
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 12),
            ],
            Row(
              children: [
                Expanded(
                  child: _SegmentButton(
                    label: 'GitHub Releases',
                    active: _mode == 0,
                    onTap: () => setState(() {
                      _mode = 0;
                      _errorText = null;
                    }),
                  ),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: _SegmentButton(
                    label: 'Doğrudan APK',
                    active: _mode == 1,
                    onTap: () => setState(() {
                      _mode = 1;
                      _errorText = null;
                    }),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            if (_mode == 0) ...[
              Container(
                decoration: BoxDecoration(
                  color: TerminalTheme.bg,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: TerminalTheme.border),
                ),
                child: Column(
                  children: [
                    SwitchListTile.adaptive(
                      key: const Key('auto_update_check_switch'),
                      dense: true,
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 0,
                      ),
                      activeTrackColor: TerminalTheme.accent,
                      title: const Text(
                        'Otomatik Güncelleme Kontrolü',
                        style: TextStyle(
                          color: TerminalTheme.textPrimary,
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      subtitle: const Text(
                        'Açılışta 6 saatte bir kontrol eder',
                        style: TextStyle(
                          color: TerminalTheme.textMuted,
                          fontSize: 10.5,
                        ),
                      ),
                      value: _autoCheck,
                      onChanged: _downloading
                          ? null
                          : (val) async {
                              setState(() => _autoCheck = val);
                              await widget.onSaveAutoCheck?.call(val);
                            },
                    ),
                    const Divider(height: 1, color: TerminalTheme.border),
                    SwitchListTile.adaptive(
                      key: const Key('auto_update_download_switch'),
                      dense: true,
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 0,
                      ),
                      activeTrackColor: TerminalTheme.accent,
                      title: const Text(
                        'Arka Planda Otomatik İndir (SHA-256)',
                        style: TextStyle(
                          color: TerminalTheme.textPrimary,
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      subtitle: const Text(
                        'Sadece SHA-256 doğrulamalı sürümleri hazırlar',
                        style: TextStyle(
                          color: TerminalTheme.textMuted,
                          fontSize: 10.5,
                        ),
                      ),
                      value: _autoDownload,
                      onChanged: _downloading
                          ? null
                          : (val) async {
                              setState(() => _autoDownload = val);
                              await widget.onSaveAutoDownload?.call(val);
                            },
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 10),
              InkWell(
                key: const Key('toggle_advanced_repo_btn'),
                borderRadius: BorderRadius.circular(10),
                onTap: () =>
                    setState(() => _showAdvancedRepo = !_showAdvancedRepo),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: TerminalTheme.bg,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: TerminalTheme.border),
                  ),
                  child: Row(
                    children: [
                      const Icon(
                        Icons.tune_rounded,
                        size: 14,
                        color: TerminalTheme.textSecondary,
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Text(
                              'Gelişmiş',
                              style: TextStyle(
                                color: TerminalTheme.textPrimary,
                                fontSize: 11.5,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            Text(
                              _showAdvancedRepo
                                  ? 'Özel depo düzenleniyor'
                                  : UpdateService.resolveGithubRepo(
                                      _repoCtrl.text,
                                    ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontFamily: TerminalTheme.monoFont,
                                color: TerminalTheme.textMuted,
                                fontSize: 10.5,
                              ),
                            ),
                          ],
                        ),
                      ),
                      Icon(
                        _showAdvancedRepo
                            ? Icons.expand_less_rounded
                            : Icons.expand_more_rounded,
                        size: 18,
                        color: TerminalTheme.textMuted,
                      ),
                    ],
                  ),
                ),
              ),
              if (_showAdvancedRepo) ...[
                const SizedBox(height: 8),
                Row(
                  children: [
                    const Expanded(
                      child: _FieldLabel('GITHUB REPO (owner/repo)'),
                    ),
                    if (_hasCustomRepo)
                      TextButton(
                        style: TextButton.styleFrom(
                          padding: EdgeInsets.zero,
                          minimumSize: Size.zero,
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        onPressed: (_checking || _downloading)
                            ? null
                            : () {
                                setState(() {
                                  _repoCtrl.text =
                                      UpdateService.defaultGithubRepo;
                                });
                              },
                        child: const Text(
                          'Varsayılana Dön',
                          style: TextStyle(
                            color: TerminalTheme.accent,
                            fontSize: 11,
                          ),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 6),
                TextField(
                  controller: _repoCtrl,
                  enabled: !_checking && !_downloading,
                  onChanged: (_) => setState(() {}),
                  style: const TextStyle(color: TerminalTheme.textPrimary),
                  cursorColor: TerminalTheme.accent,
                  decoration: _inputDecoration(UpdateService.defaultGithubRepo),
                ),
              ],
              const SizedBox(height: 10),
              ElevatedButton(
                style: ElevatedButton.styleFrom(
                  backgroundColor: TerminalTheme.accentDim,
                  foregroundColor: TerminalTheme.accent,
                  elevation: 0,
                  side: BorderSide(
                    color: TerminalTheme.accent.withValues(alpha: 0.5),
                  ),
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10),
                  ),
                ),
                onPressed: (_checking || _downloading) ? null : _checkUpdates,
                child: Text(
                  _checking ? 'Kontrol ediliyor...' : 'Güncellemeleri Kontrol Et',
                  style: const TextStyle(fontWeight: FontWeight.w700),
                ),
              ),
            ] else ...[
              const _FieldLabel('DOĞRUDAN APK BAĞLANTISI (HTTPS / LAN)'),
              const SizedBox(height: 6),
              TextField(
                controller: _directUrlCtrl,
                enabled: !_downloading,
                style: const TextStyle(color: TerminalTheme.textPrimary),
                cursorColor: TerminalTheme.accent,
                decoration: _inputDecoration(
                  'https://... veya http://192.168.x.x/app.apk',
                ),
              ),
              const SizedBox(height: 8),
              const _FieldLabel('SHA-256 ÖZETİ (ÖNERİLİR)'),
              const SizedBox(height: 6),
              TextField(
                controller: _sha256Ctrl,
                enabled: !_downloading,
                style: const TextStyle(
                  fontFamily: TerminalTheme.monoFont,
                  color: TerminalTheme.textPrimary,
                  fontSize: 12,
                ),
                cursorColor: TerminalTheme.accent,
                decoration: _inputDecoration('Doğrulama için 64 karakter hex'),
              ),
              const SizedBox(height: 10),
              ElevatedButton.icon(
                style: ElevatedButton.styleFrom(
                  backgroundColor: TerminalTheme.accent,
                  foregroundColor: TerminalTheme.bg,
                  elevation: 0,
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10),
                  ),
                ),
                onPressed: _downloading ? null : _installFromDirectUrl,
                icon: const Icon(Icons.download_rounded, size: 18),
                label: Text(
                  _downloading ? 'İndiriliyor...' : 'APK İndir ve Yükle',
                  style: const TextStyle(fontWeight: FontWeight.w700),
                ),
              ),
            ],
            if (_statusText != null) ...[
              const SizedBox(height: 10),
              Text(
                _statusText!,
                style: const TextStyle(
                  fontFamily: TerminalTheme.monoFont,
                  color: TerminalTheme.accent,
                  fontSize: 11.5,
                ),
              ),
            ],
            if (_errorText != null) ...[
              const SizedBox(height: 10),
              Text(
                _errorText!,
                style: const TextStyle(
                  color: TerminalTheme.warning,
                  fontSize: 12,
                ),
              ),
            ],
            if (_downloading) ...[
              const SizedBox(height: 10),
              ClipRRect(
                borderRadius: BorderRadius.circular(4),
                child: LinearProgressIndicator(
                  value: _progress > 0 ? _progress : null,
                  backgroundColor: TerminalTheme.bg,
                  color: TerminalTheme.accent,
                  minHeight: 5,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                '${(_progress * 100).round()}%',
                textAlign: TextAlign.right,
                style: const TextStyle(
                  fontFamily: TerminalTheme.monoFont,
                  color: TerminalTheme.textSecondary,
                  fontSize: 11,
                ),
              ),
            ],
            const SizedBox(height: 12),
            InkWell(
              borderRadius: BorderRadius.circular(10),
              onTap: () => setState(() => _showGuide = !_showGuide),
              child: Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: TerminalTheme.bg,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: TerminalTheme.border),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        const Icon(
                          Icons.help_outline_rounded,
                          size: 15,
                          color: TerminalTheme.accent,
                        ),
                        const SizedBox(width: 6),
                        const Expanded(
                          child: Text(
                            'Nasıl Çalışır?',
                            style: TextStyle(
                              color: TerminalTheme.textPrimary,
                              fontSize: 12,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                        Icon(
                          _showGuide
                              ? Icons.expand_less_rounded
                              : Icons.expand_more_rounded,
                          size: 18,
                          color: TerminalTheme.textMuted,
                        ),
                      ],
                    ),
                    if (_showGuide) ...[
                      const SizedBox(height: 8),
                      const Text(
                        '• GitHub Releases: Varsayılan olarak doğrudan ${UpdateService.defaultGithubRepo} deposundan 6 saatte bir otomatik kontrol edilir.\n'
                        '• Arka Plan İndirme: Yalnızca SHA-256 doğrulama özeti bulunan sürümler indirilir; özet eksikse indirme engellenir (fail-closed) ve açık onay gerekir.\n'
                        '• Android güvenliği gereği sessiz kök (root) kurulum yapılmaz; sistem kurulum ekranında 1 dokunuşla onay gerekir.\n'
                        '• Favori ve listeleriniz güncelleme sırasında korunur.',
                        style: TextStyle(
                          color: TerminalTheme.textSecondary,
                          fontSize: 11.5,
                          height: 1.4,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _downloading ? null : () => Navigator.of(context).pop(),
          child: const Text(
            'Kapat',
            style: TextStyle(color: TerminalTheme.textSecondary),
          ),
        ),
      ],
    );
  }

  static Widget _monoPill(String text, Color color) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: TerminalTheme.bg,
        borderRadius: BorderRadius.circular(TerminalTheme.radiusPill),
        border: Border.all(color: TerminalTheme.border),
      ),
      child: Text(
        text,
        style: TextStyle(
          fontFamily: TerminalTheme.monoFont,
          color: color,
          fontSize: 11,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}
