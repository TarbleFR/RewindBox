part of '../my_games_list.dart';

/// Secondary-display, video preview, background and music-ducking logic for
/// the system games list.
///
/// Pushes selection metadata/artwork to the secondary hardware display,
/// drives the primary/secondary video previews, updates the ambient
/// background, and ducks background music while a video plays. All state
/// lives on the host [State]; this extension only moves the methods out of
/// the monolith — behaviour is unchanged. `setState` calls route through the
/// host [rebuild] bridge and the host static `_log` is qualified as
/// `_SystemGamesListState._log` (both required from an extension).
extension _SecondaryDisplay on _SystemGamesListState {
  bool get _previewIsSuppressed => _isGameLaunching ||
      FrontendMediaGate.instance.blocked || GameService.isGameLaunchInProgress;

  void _onFrontendMediaGateChanged() {
    if (mounted && !_previewIsSuppressed) _startVideoTimer();
  }

  /// An idle interface lets the preview finish its current pass, then shows
  /// the artwork again (music back at full volume); an input restarts it.
  void _onUserActivity() {
    if (!mounted) return;
    if (UserActivityMonitor.instance.idle) {
      final controller = _videoController;
      if (controller == null || _idleWatchedPreview == controller) return;
      _idleWatchedPreview?.removeListener(_idlePreviewListener);
      _idleWatchedPreview = controller;
      unawaited(controller.setLooping(false).catchError((Object _) {}));
      controller.addListener(_idlePreviewListener);
      return;
    }
    final watched = _idleWatchedPreview;
    _idleWatchedPreview = null;
    if (watched != null) {
      watched.removeListener(_idlePreviewListener);
      if (watched == _videoController) {
        unawaited(watched.setLooping(true).catchError((Object _) {}));
      }
    }
    if (_previewEndedWhileIdle) {
      _previewEndedWhileIdle = false;
      if (_selectedGame != null &&
          !_showVideo &&
          _videoTimer == null &&
          !_previewIsSuppressed) {
        _startVideoTimer();
      }
    }
  }

  void _onIdlePreviewTick() {
    final controller = _idleWatchedPreview;
    if (controller == null || controller != _videoController) return;
    final value = controller.value;
    if (!value.isInitialized || value.isPlaying) return;
    if (value.duration <= Duration.zero || value.position < value.duration) {
      return;
    }
    controller.removeListener(_idlePreviewListener);
    _idleWatchedPreview = null;
    _previewEndedWhileIdle = true;
    _invalidateVideoPreview(updateDucking: true, fadeOut: true);
  }

  /// Grid cards never expose a video-audio control and their primary preview is
  /// not visible. Keep those previews silent even when the global list/carousel
  /// preview sound preference is enabled.
  bool _previewAudioEnabled(ConfigModel config) =>
      config.videoSound && config.gameViewMode != 'grid';

  /// Hard reset of the video preview system (a move of the selection: the
  /// carousel's background fades out).
  void _resetVideoState() {
    _invalidateVideoPreview(updateDucking: false, fadeOut: true);
  }

  /// Graceful termination of video resources with state synchronization.
  ///
  /// Launch callers await this barrier so AVPlayer cannot keep decoding or
  /// owning the audio session underneath an in-process emulator.
  Future<void> _stopVideoAndCleanup() async {
    _invalidateVideoPreview(updateDucking: true);
    // The carousel's fade-out is only for the eye: the player goes now.
    final linger = _backdropLinger;
    if (linger != null && !linger.isCompleted) linger.complete();
    try {
      await _videoTransition;
    } catch (error) {
      _SystemGamesListState._log.w(
        'Video teardown barrier failed before gameplay: $error',
      );
    }
  }

  void _invalidateVideoPreview({
    required bool updateDucking,
    bool fadeOut = false,
  }) {
    _videoGeneration++;
    _videoTimer?.cancel();
    _videoTimer = null;
    final controller = _videoController;
    _videoController = null;
    // Behind the carousel, the last picture fades out before the player goes.
    final linger = fadeOut &&
            controller != null &&
            identical(_videoBackdrop.value, controller)
        ? CarouselVideoBackdrop.linger
        : Duration.zero;

    if (mounted) {
      if (_showVideo || _isVideoLoading) {
        _videoUi(() {
          _showVideo = false;
          _isVideoLoading = false;
        });
      } else {
        _publishVideoBackdrop();
      }
    }

    if (controller != null) {
      _videoTransition = _videoTransition
          .catchError((Object _) {})
          .then(
            (_) => _disposeVideoController(
              controller,
              reason: 'invalidate',
              linger: linger,
            ),
          );
    }
    if (updateDucking) _updateMusicDucking();
  }

  /// Applies a change of the preview's state. The list's details panel shows
  /// it: this screen rebuilds. Elsewhere only the carousel's background
  /// follows it ([_videoBackdrop]); nothing else is rebuilt.
  void _videoUi(VoidCallback change) {
    if (!mounted) return;
    if (_showsSelectionHere) {
      rebuild(change);
    } else {
      change();
    }
    _publishVideoBackdrop();
  }

  /// The controller the carousel's background shows: the preview while it
  /// plays in the carousel view, else null.
  void _publishVideoBackdrop() {
    final carousel = widget.system.folderName != 'music' &&
        _configProvider.config.gameViewMode == 'carousel';
    final next = carousel && _showVideo ? _videoController : null;
    if (!identical(_videoBackdrop.value, next)) _videoBackdrop.value = next;
  }

  /// Whether the current view shows the selection's preview: the list's
  /// details panel when Game Info is on; the carousel's background when that
  /// choice is on ([CarouselVideoBackground]), outside Low Power Mode and
  /// reduced motion; never the grid.
  bool _previewWanted(ConfigModel config) {
    if (config.gameViewMode == 'grid') return false;
    if (config.gameViewMode == 'carousel' &&
        widget.system.folderName != 'music') {
      return CarouselVideoBackground.enabled.value &&
          !LiquidMotionClock.instance.lowPower &&
          LiquidGlassTheme.of(context).motionEnabled(context);
    }
    return config.showGameInfo;
  }

  /// The carousel's video background was switched on or off.
  void _onCarouselVideoChoice() {
    if (!mounted || _configProvider.config.gameViewMode != 'carousel') return;
    if (CarouselVideoBackground.enabled.value) {
      if (_selectedGame != null &&
          !_showVideo &&
          _videoTimer == null &&
          !_previewIsSuppressed) {
        _startVideoTimer();
      }
    } else {
      _invalidateVideoPreview(updateDucking: true, fadeOut: true);
    }
  }

  Future<void> _disposeVideoController(
    VideoPlayerController controller, {
    required String reason,
    Duration linger = Duration.zero,
  }) async {
    try {
      if (controller.value.isInitialized) {
        await controller.setVolume(0.0);
        await controller.pause();
      }
    } catch (error) {
      _SystemGamesListState._log.w('Video stop failed ($reason): $error');
    }
    if (linger > Duration.zero) {
      // Paused and silent; its last picture fades out behind the carousel.
      // A stop before a game cuts this short ([_stopVideoAndCleanup]).
      final wait = Completer<void>();
      _backdropLinger = wait;
      final timer = Timer(linger, () {
        if (!wait.isCompleted) wait.complete();
      });
      await wait.future;
      timer.cancel();
      if (identical(_backdropLinger, wait)) _backdropLinger = null;
    }
    try {
      await controller.dispose();
    } catch (error) {
      _SystemGamesListState._log.w('Video dispose failed ($reason): $error');
    }
  }

  Future<void> _fadeVideoVolume(
    VideoPlayerController controller, {
    required int generation,
    required double target,
  }) async {
    if (target <= 0) {
      await controller.setVolume(0.0);
      return;
    }
    // Readiness and cancellation are handled above. This short ramp only
    // removes the initial audio edge/click after the first decoded frame.
    const steps = 4;
    for (var step = 1; step <= steps; step++) {
      if (!mounted || _previewIsSuppressed ||
          generation != _videoGeneration ||
          _videoController != controller) {
        return;
      }
      await controller.setVolume(target * step / steps);
      if (step < steps) {
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
    }
  }

  /// Orchestrates background tasks triggered by game selection changes.
  void _performBackgroundOperationsForSelectedGame({bool force = false}) {
    if (_selectedGame == null || !mounted || _previewIsSuppressed) return;

    // Nothing heavy while the selection moves: it all runs once it rests
    // (the _fastNavEndTimer of the host calls back with force). A box
    // correction waiting for the previous game is dropped.
    if (!_selectionSettled && !force) {
      GameBoxEnhance.prepareSoon(const []);
      return;
    }

    _prepareSharpBox(_selectedGame!);
    // Only the list's details panel shows it (a query on this thread).
    if (_showsSelectionHere) _loadLocalizedDescription();
    _startVideoTimer();
    _updateBackground(_selectedGame!);
    _updateSecondaryDisplay(_selectedGame!);
    _updateMusicDucking();
  }

  /// The selected game's front and back are corrected in the background
  /// once the selection rests on it (docs/game-box-3d.md § 28): its box opens
  /// already sharp, and the library shows the copies.
  void _prepareSharpBox(GameModel game) {
    if (widget.system.folderName == 'music') return;
    final folder = GameBoxLibrary.folderFor(game, widget.system, isAllMode: _isAllModeList);
    final mode = _configProvider.config.gameViewMode;
    if (mode != 'carousel' && mode != 'grid') {
      GameBoxEnhance.prepareSoon(
        [GameBoxLibrary.mediaPath(game, folder, GameBoxMediaKind.front.folder, _fileProvider)],
        delay: const Duration(milliseconds: 1400),
      );
      return;
    }
    GameBoxEnhance.prepareSoon([
      GameBoxLibrary.mediaPath(game, folder, GameBoxMediaKind.front.folder, _fileProvider),
      GameBoxLibrary.mediaPath(game, folder, GameBoxMediaKind.back.folder, _fileProvider),
    ]);
  }

  /// Synchronizes selection metadata and assets with secondary hardware displays.
  ///
  /// [forceMediaRefresh] forces a push even when every media path is unchanged
  /// and bumps [SecondaryDisplayStateData.mediaRevision]. Use it after a
  /// re-scrape (forceOverwrite) rewrites the art in place: the paths stay the
  /// same, so the dedup below would otherwise skip the update and the secondary
  /// engine would keep showing the stale cached bitmap.
  Future<void> _updateSecondaryDisplay(
    GameModel game, {
    bool forceMediaRefresh = false,
  }) async {
    if (_isNavigatingBack) return;
    if (_secondaryDisplayState == null) {
      // iOS TV menu (Build 447, docs/external-display-universal.md § 8 bis):
      // the selection's images, only while a TV shows the menu. The Android
      // path below is unchanged.
      if (SecondaryDisplayBridge.instance.forwardsSelections) {
        await _forwardSelectionToTV(game);
      }
      return;
    }

    final systemFolderName =
        (widget.system.folderName == 'all' ||
                widget.system.folderName == SystemFolderNames.favorites) &&
            game.systemFolderName != null
        ? game.systemFolderName!
        : widget.system.primaryFolderName;

    // Media resolution hierarchy.
    final screenshotPath = game.getScreenshotPath(
      systemFolderName,
      _fileProvider,
    );

    final fanartPath = game.getImagePath(
      systemFolderName,
      'fanarts',
      _fileProvider,
    );

    final wheelPath = game.getImagePath(
      systemFolderName,
      'wheels',
      _fileProvider,
    );

    final videoPath = _getVideoPath(game);
    final videoExists = await _fileProvider.fileExists(videoPath);

    final configProvider = mounted
        ? context.read<SqliteConfigProvider>()
        : null;
    final isVideoMuted = !_previewAudioEnabled(configProvider!.config);
    final isScraperLoggedIn = await ScreenScraperService.hasSavedCredentials();

    final isMusicSystem = widget.system.folderName == 'music';

    // State optimization: Skip updates if metadata remains identical. A forced
    // media refresh (post re-scrape) always pushes — the paths are unchanged
    // but their bytes are not, so the secondary engine must be told to re-decode.
    final currentState = _secondaryDisplayState?.value;
    final bool shouldUpdate =
        forceMediaRefresh ||
        currentState == null ||
        currentState.systemName != widget.system.realName ||
        currentState.gameId !=
            (isMusicSystem
                ? MusicPlayerService().activeTrack?.romPath
                : game.romPath) ||
        currentState.gameFanart !=
            (isMusicSystem
                ? null
                : (File(fanartPath).existsSync() ? fanartPath : null)) ||
        currentState.gameScreenshot !=
            (isMusicSystem
                ? null
                : (File(screenshotPath).existsSync()
                      ? screenshotPath
                      : null)) ||
        currentState.gameVideo !=
            (isMusicSystem ? null : (videoExists ? videoPath : null)) ||
        currentState.gameWheel !=
            (isMusicSystem
                ? null
                : (File(wheelPath).existsSync() ? wheelPath : null)) ||
        currentState.isVideoMuted != isVideoMuted ||
        currentState.isGameLaunching != _isGameLaunching;

    if (shouldUpdate && !_previewIsSuppressed && !_isNavigatingBack) {
      final bool hasFanart = !isMusicSystem && File(fanartPath).existsSync();
      final bool hasScreenshot =
          !isMusicSystem && File(screenshotPath).existsSync();
      final bool hasWheel = !isMusicSystem && File(wheelPath).existsSync();

      // ignore: unawaited_futures
      _secondaryDisplayState?.updateState(
        systemName: widget.system.realName,
        gameFanart: hasFanart ? fanartPath : null,
        gameScreenshot: hasScreenshot ? screenshotPath : null,
        clearFanart: !hasFanart,
        clearScreenshot: !hasScreenshot,
        gameWheel: hasWheel ? wheelPath : null,
        clearWheel: !hasWheel,
        gameVideo: null, // Reset video state during active scrolling.
        clearVideo: true,
        gameImageBytes: null,
        clearImageBytes: isMusicSystem
            ? (MusicPlayerService().activeTrack == null)
            : true,
        isGameSelected: true,
        isVideoMuted: isVideoMuted,
        backgroundColor: mounted
            ? Theme.of(context).scaffoldBackgroundColor.toARGB32()
            : null,
        isGameLaunching: _isGameLaunching,
        gameId: isMusicSystem
            ? MusicPlayerService().activeTrack?.romPath
            : game.romPath,
        isScraperLoggedIn: isScraperLoggedIn,
        // Bump the revision on a forced refresh so the secondary engine evicts
        // its now-stale cached bitmaps and re-decodes the same paths from disk.
        mediaRevision: forceMediaRefresh
            ? (currentState?.mediaRevision ?? 0) + 1
            : null,
        // Panel is shown only by the launch push / live poll; browsing and
        // returning from a game hide it (it fades out on the secondary screen).
        showAchievementPanel: false,
      );
    }

    _updateMusicDucking();

    // Special handling for cover art extraction in Music mode.
    if (isMusicSystem) {
      final musicService = MusicPlayerService();
      final activeTrack = musicService.activeTrack;

      if (activeTrack != null) {
        final String? activeRomPath = activeTrack.romPath;

        if (activeRomPath != null) {
          final currentBytes = _secondaryDisplayState?.value?.gameImageBytes;
          final activeBytes = musicService.activePicture;

          if (activeBytes != null &&
              !listEquals(activeBytes, currentBytes) &&
              !_isNavigatingBack) {
            // ignore: unawaited_futures
            _secondaryDisplayState?.updateState(
              gameImageBytes: activeBytes,
              gameId: activeRomPath,
            );
          } else if (activeBytes == null) {
            _musicExtractionTimer?.cancel();
            _musicExtractionTimer = Timer(
              const Duration(milliseconds: 250),
              () {
                musicService.extractPicture(activeRomPath).then((
                  Uint8List? bytes,
                ) {
                  if (bytes != null && mounted) {
                    final latestBytes =
                        _secondaryDisplayState?.value?.gameImageBytes;
                    if (!listEquals(bytes, latestBytes) && !_isNavigatingBack) {
                      _secondaryDisplayState?.updateState(
                        gameImageBytes: bytes,
                        gameId: activeRomPath,
                      );
                    }
                  }
                });
              },
            );
          }
        }
      } else {
        _secondaryDisplayState?.updateState(
          gameImageBytes: null,
          clearImageBytes: true,
        );
      }
    }
  }

  /// iOS TV menu: the same media resolution as the Android push, images
  /// only (no video decoder nor music artwork bytes on the TV), skipped when
  /// the TV already shows that selection.
  Future<void> _forwardSelectionToTV(GameModel game) async {
    final systemFolderName =
        (widget.system.folderName == 'all' ||
                widget.system.folderName == SystemFolderNames.favorites) &&
            game.systemFolderName != null
        ? game.systemFolderName!
        : widget.system.primaryFolderName;
    final isMusicSystem = widget.system.folderName == 'music';
    String? present(String path) =>
        !isMusicSystem && path.isNotEmpty && File(path).existsSync()
        ? path
        : null;
    final fanart = present(
      game.getImagePath(systemFolderName, 'fanarts', _fileProvider),
    );
    final screenshot = present(
      game.getScreenshotPath(systemFolderName, _fileProvider),
    );
    final wheel = present(
      game.getImagePath(systemFolderName, 'wheels', _fileProvider),
    );
    final gameId = isMusicSystem
        ? MusicPlayerService().activeTrack?.romPath
        : game.romPath;
    final bridge = SecondaryDisplayBridge.instance;
    if (SecondaryDisplayBridge.showsSelection(
      bridge.latest,
      systemName: widget.system.realName,
      gameId: gameId,
      fanart: fanart,
      screenshot: screenshot,
      wheel: wheel,
      isGameLaunching: _isGameLaunching,
    )) {
      return;
    }
    final isScraperLoggedIn = await ScreenScraperService.hasSavedCredentials();
    if (!mounted ||
        _previewIsSuppressed ||
        _isNavigatingBack ||
        _selectedGame != game) {
      return;
    }
    final backgroundColor = Theme.of(
      context,
    ).scaffoldBackgroundColor.toARGB32();
    await bridge.forward(
      (current) => SecondaryDisplayBridge.gameSelected(
        current,
        systemName: widget.system.realName,
        gameId: gameId,
        fanart: fanart,
        screenshot: screenshot,
        wheel: wheel,
        backgroundColor: backgroundColor,
        isGameLaunching: _isGameLaunching,
        isScraperLoggedIn: isScraperLoggedIn,
      ),
    );
  }

  /// Pushes specific video path updates to the secondary screen.
  Future<void> _updateSecondaryDisplayVideo(GameModel game) async {
    if (_secondaryDisplayState == null || _previewIsSuppressed ||
        _isNavigatingBack ||
        _selectedGame != game) {
      return;
    }

    final videoPath = _getVideoPath(game);
    final videoExists = await _fileProvider.fileExists(videoPath);

    if (videoExists && !_previewIsSuppressed && !_isNavigatingBack && _selectedGame == game) {
      // ignore: unawaited_futures
      _secondaryDisplayState?.updateState(gameVideo: videoPath);
      _updateMusicDucking();
    }
  }

  /// Dynamically adjusts background music volume to prevent audio conflicts with video previews.
  void _updateMusicDucking() {
    if (!mounted || _previewIsSuppressed) return;

    final config = context.read<SqliteConfigProvider>().config;

    // Suppress ducking within the Music Player system itself.
    if (widget.system.folderName == 'music') return;

    if (!_previewAudioEnabled(config)) {
      MusicPlayerService().setDucked(false);
      return;
    }

    // Condition 2: Video is actually playing on primary
    bool primaryIsPlaying = _showVideo && !_isGameLaunching;

    // Condition 3: Secondary screen is active and actually playing a video
    final secondaryState = _secondaryDisplayState?.value;
    bool secondaryIsPlaying =
        (secondaryState?.isSecondaryActive ?? false) &&
        (secondaryState?.gameVideo != null);

    final shouldDuck = primaryIsPlaying || secondaryIsPlaying;
    MusicPlayerService().setDucked(shouldDuck);
  }

  void _updateBackground(GameModel game) {
    if (!mounted || _previewIsSuppressed ||
        widget.system.folderName == 'all' ||
        widget.system.folderName == SystemFolderNames.favorites) {
      return;
    }

    final systemFolderName = widget.system.primaryFolderName;

    // Resolve game background: Prioritize high-resolution fanart, fallback to screenshot, then system default.
    String imagePath = game.getImagePath(
      systemFolderName,
      'fanarts',
      _fileProvider,
    );
    bool exists = _fileProvider.cachedFileExists(imagePath);

    if (!exists) {
      imagePath = game.getScreenshotPath(systemFolderName, _fileProvider);
      exists = _fileProvider.cachedFileExists(imagePath);
    }

    final ImageProvider imageProvider;
    if (exists) {
      imageProvider = FileImage(File(imagePath));
    } else {
      // Hardware-specific fallback if no game-specific art is resolved.
      final sysId =
          (widget.system.folderName == 'all' ||
                  widget.system.folderName == SystemFolderNames.favorites) &&
              game.systemFolderName != null
          ? game.systemFolderName!
          : widget.system.id;
      final path =
          'assets/images/logos/$sysId.webp'; // Correcting to logo fallback for grid consistency.
      imageProvider = AssetImage(path);
      imagePath = path;
    }

    context.read<SystemBackgroundProvider>().updateImage(
      imageProvider,
      imagePath: imagePath,
    );
  }

  /// Initiates the media preview sequence for the primary and secondary displays.
  void _startVideoTimer() {
    _videoTimer?.cancel();
    _videoTimer = null;
    if (!mounted || _previewIsSuppressed || _isGameLaunching) return;

    final generation = _videoGeneration;
    final scheduledGame = _selectedGame;
    if (scheduledGame == null) return;

    final config = _configProvider.config;
    if (!_previewWanted(config) &&
        _secondaryDisplayState == null &&
        !SecondaryDisplayBridge.instance.forwardsSelections) {
      if (_isVideoLoading) {
        _videoUi(() => _isVideoLoading = false);
      }
      return;
    }

    // Keep the artwork/details stable for two seconds before AVPlayer is even
    // created. Rapid navigation therefore only resets this cancellable timer;
    // stale selections never initialize an audio/video pipeline.
    if (!_isVideoLoading) {
      _videoUi(() => _isVideoLoading = true);
    }
    void start() {
      _videoTimer = null;
      if (!mounted || _previewIsSuppressed ||
          _isGameLaunching ||
          generation != _videoGeneration ||
          _selectedGame != scheduledGame) {
        if (mounted && generation == _videoGeneration) {
          _videoUi(() => _isVideoLoading = false);
        }
        return;
      }

      unawaited(
        _startVideoPreviewForSelection(scheduledGame, generation: generation),
      );
    }

    // The carousel's background starts sooner: the selection has already
    // rested before this timer is armed.
    _videoTimer = _configProvider.config.gameViewMode == 'carousel'
        ? Timer(_SystemGamesListState._carouselVideoStartDelay, start)
        : Timer(_SystemGamesListState._videoStartDelay, start);
  }

  Future<void> _startVideoPreviewForSelection(
    GameModel scheduledGame, {
    required int generation,
  }) async {
    if (!mounted || _previewIsSuppressed ||
        generation != _videoGeneration ||
        _selectedGame != scheduledGame) {
      return;
    }

    await _updateSecondaryDisplayVideo(scheduledGame);
    if (!mounted || _previewIsSuppressed ||
        generation != _videoGeneration ||
        _selectedGame != scheduledGame) {
      return;
    }

    if (_previewWanted(context.read<SqliteConfigProvider>().config)) {
      await _initializeVideo(scheduledGame, generation: generation);
    } else if (mounted && generation == _videoGeneration) {
      _videoUi(() => _isVideoLoading = false);
    }
  }

  /// Initializes one preview generation. Controller destruction/creation is
  /// serialized so two AVPlayers can never own audio output at the same time.
  Future<void> _initializeVideo(
    GameModel game, {
    required int generation,
  }) async {
    if (!mounted || _previewIsSuppressed || generation != _videoGeneration || _selectedGame != game) {
      return;
    }
    final config = context.read<SqliteConfigProvider>().config;
    if (!_previewWanted(config) || _isGameLaunching) {
      return;
    }

    _videoUi(() => _isVideoLoading = true);
    final videoPath = _getVideoPath(game);
    final exists = _fileProvider.isInitialized
        ? await _fileProvider.fileExists(videoPath)
        : File(videoPath).existsSync();
    if (!mounted || _previewIsSuppressed || generation != _videoGeneration || _selectedGame != game) {
      return;
    }
    if (!exists) {
      _videoUi(() {
        _showVideo = false;
        _isVideoLoading = false;
      });
      return;
    }

    final transition = _videoTransition.catchError((Object _) {}).then((
      _,
    ) async {
      if (!mounted || _previewIsSuppressed || generation != _videoGeneration || _selectedGame != game) {
        return;
      }
      final old = _videoController;
      _videoController = null;
      if (old != null) {
        await _disposeVideoController(old, reason: 'replacement');
      }
      if (!mounted || _previewIsSuppressed || generation != _videoGeneration || _selectedGame != game) {
        return;
      }

      final controller = VideoPlayerController.file(File(videoPath));
      try {
        await controller.initialize();
        if (!mounted || _previewIsSuppressed ||
            generation != _videoGeneration ||
            _selectedGame != game) {
          await _disposeVideoController(controller, reason: 'stale-initialize');
          return;
        }

        await controller.setVolume(0.0);
        await controller.setLooping(true);
        if (_previewIsSuppressed || generation != _videoGeneration) {
          await _disposeVideoController(controller, reason: 'game-started-before-play');
          return;
        }
        await controller.play();
        if (!mounted || _previewIsSuppressed ||
            generation != _videoGeneration ||
            _selectedGame != game) {
          await _disposeVideoController(controller, reason: 'stale-play');
          return;
        }

        _videoController = controller;
        _videoUi(() {
          _showVideo = true;
          _isVideoLoading = false;
        });
        await _fadeVideoVolume(
          controller,
          generation: generation,
          target: _previewAudioEnabled(config) ? 1.0 : 0.0,
        );
        _updateMusicDucking();
      } catch (error) {
        await _disposeVideoController(controller, reason: 'initialize-error');
        if (mounted && generation == _videoGeneration) {
          _videoUi(() {
            _showVideo = false;
            _isVideoLoading = false;
          });
        }
        _SystemGamesListState._log.e(
          'Error initializing video generation $generation: $error',
        );
      }
    });
    _videoTransition = transition;
    await transition;
    if (mounted && generation == _videoGeneration && !_showVideo) {
      _videoUi(() => _isVideoLoading = false);
    }
  }

  /// Resolves the absolute filesystem path for the targeted game video.
  String _getVideoPath(GameModel game) {
    final systemFolderName =
        (widget.system.folderName == 'all' ||
                widget.system.folderName == SystemFolderNames.favorites) &&
            game.systemFolderName != null
        ? game.systemFolderName!
        : widget.system.primaryFolderName;

    return game.getVideoPath(systemFolderName, _fileProvider);
  }
}
