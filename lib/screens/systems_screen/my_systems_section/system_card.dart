import 'package:flutter/material.dart';
import 'package:neostation/l10n/app_locale.dart';
import 'package:flutter_localization/flutter_localization.dart';
import 'package:neostation/models/my_systems.dart';
import 'package:neostation/providers/neo_assets_provider.dart';
import 'package:neostation/services/music_player_service.dart';
import 'package:neostation/services/sfx_service.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:provider/provider.dart';
import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:material_symbols_icons/symbols.dart';
import '../../../l10n/glacier_locale.dart';
import '../../../themes/glacier_theme.dart';
import '../../../themes/corner_radii.dart';
import '../../../themes/liquid_glass_theme.dart';
import '../../../widgets/neo_glass.dart';
import '../../../widgets/console_bubble_transition.dart';
import '../../../widgets/shaders/shader_gif_widget.dart';
import '../../../widgets/shaders/music_card_shader_background.dart';
import '../../../utils/image_utils.dart';
import '../../../widgets/system_logo_fallback.dart';
import '../../../utils/game_utils.dart';

/// A premium card component representing a system or a 'Recent Game' entry.
///
/// Supports dynamic background effects (GIFs, Shaders, Music Covers), localized
/// metadata display, and specialized layouts for 'Recent Games'.
class SystemCard extends StatefulWidget {
  const SystemCard({
    super.key,
    required this.info,
    this.onTap,
    this.isSelected = false,
    this.backgroundCacheWidth = 512,
    this.carouselArtworkOnly = false,
    this.glacierRadius,
  });

  /// The system or game metadata resolved for this card.
  final SystemInfo info;

  /// Interaction callback for pointer/controller selection.
  final VoidCallback? onTap;

  /// Whether this card currently has visual focus in the grid.
  final bool isSelected;

  /// Decode width for the card's background image. Defaults to 512 (grid
  /// cards); the carousel passes 1024 since its cards are much larger.
  final int backgroundCacheWidth;

  /// Carousel artwork is already branded; never append the grid logo/footer.
  final bool carouselArtworkOnly;

  /// Set by the RewindBox Glacier grid: the card is drawn with the Glacier
  /// template (full-bleed art, name at the bottom) and this corner radius.
  final double? glacierRadius;

  @override
  State<SystemCard> createState() => _SystemCardState();
}

/// Corners of a grid system card around its art.
///
/// The art sits [artInset] inside the card and is rounded with the theme's
/// internal radius (the Corners setting). A card clip or bubble rounder than
/// that radius plus the inset cuts across the art's top corners: a wide arc
/// over a few pixels, which reads as a straight bevel, while the bottom
/// corners, above the logo, keep their round. The card and its bubble are
/// therefore never rounder than the art plus its inset, so the four corners
/// of the art are alike.
abstract final class SystemCardCorners {
  /// Space between the card's edge and its art (top, left and right).
  static double get artInset => 4.r;

  /// Corner radius of the art, as the card draws it.
  static double art(BuildContext context) =>
      Theme.of(context).extension<CornerRadii>()?.radiusInternalRadius ?? 9.r;

  /// Clip of the card.
  static double clip(BuildContext context) => art(context);

  /// Outer NeoStation bubble/card radius of the card and grid focus frame.
  static double bubble(BuildContext context) =>
      Theme.of(context).extension<CornerRadii>()?.radiusExternalRadius ?? 14.r;
}

class _SystemCardState extends State<SystemCard> {
  late final FocusNode _focusNode;
  late final GlobalKey _contentStackKey;
  final MusicPlayerService _musicPlayerService = MusicPlayerService();

  /// In-memory cache for resolved ID3v2 album art.
  Uint8List? _resolvedMusicCoverBytes;
  bool _isResolvingMusicCover = false;
  String? _coverResolutionPath;
  String? _lastActiveTrackPath;
  bool _listeningToMusic = false;

  String? _themeBackgroundPath;
  bool _themeBackgroundExists = false;
  String _lastThemeFolder = '';

  /// The art is the embedded pack's image, shown because the active pack has
  /// none for this system; it is inset by [NeoAssetsProvider.fallbackInset].
  bool _themeBackgroundIsFallback = false;
  double _fallbackInset = 0;

  /// Cached wheel file and existence check — computed once, not on every build.
  File? _cachedWheelFile;
  bool _cachedHasWheelFile = false;

  /// Hierarchy for music cover resolution:
  /// Active Instance Art > Cached Resolved Art > Last Known Picture.
  Uint8List? get _musicCoverBytes =>
      _musicPlayerService.activePicture ??
      _resolvedMusicCoverBytes ??
      _musicPlayerService.currentPicture;

  @override
  void initState() {
    super.initState();
    _focusNode = FocusNode(skipTraversal: true);
    _contentStackKey = GlobalKey(
      debugLabel: 'system_card_${widget.info.title}',
    );
    _syncMusicListener();
    _resolveWheelFile();
  }

  void _syncMusicListener() {
    final wantsMusic = widget.info.folderName == 'music';
    if (wantsMusic == _listeningToMusic) return;
    _listeningToMusic = wantsMusic;
    if (wantsMusic) {
      _musicPlayerService.addListener(_handleMusicStateChanged);
      _handleMusicStateChanged();
    } else {
      _musicPlayerService.removeListener(_handleMusicStateChanged);
      _resolvedMusicCoverBytes = null;
      _coverResolutionPath = null;
      _lastActiveTrackPath = null;
    }
  }

  void _resolveWheelFile() {
    final customWheelPath = widget.info.customWheelImage;
    if (widget.info.isGame &&
        customWheelPath != null &&
        customWheelPath.isNotEmpty) {
      _cachedWheelFile = File(customWheelPath);
      _cachedHasWheelFile = _cachedWheelFile!.existsSync();
    } else {
      _cachedWheelFile = null;
      _cachedHasWheelFile = false;
    }
  }

  @override
  void didUpdateWidget(SystemCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    final folderChanged =
        oldWidget.info.folderName != widget.info.folderName ||
        oldWidget.info.primaryFolderName != widget.info.primaryFolderName;
    if (folderChanged) {
      _themeBackgroundPath = null;
      _lastThemeFolder = '';
    }
    if (oldWidget.info.folderName != widget.info.folderName) {
      _syncMusicListener();
    }
    if (oldWidget.info.customWheelImage != widget.info.customWheelImage ||
        folderChanged) {
      _resolveWheelFile();
    }
  }

  @override
  void dispose() {
    if (_listeningToMusic) {
      _musicPlayerService.removeListener(_handleMusicStateChanged);
      _listeningToMusic = false;
    }
    _focusNode.dispose();
    super.dispose();
  }

  /// Synchronizes the card visual state with the global music player state.
  void _handleMusicStateChanged() {
    if (!mounted || widget.info.folderName != 'music') return;

    final activePath = _musicPlayerService.activeTrack?.romPath;
    if (activePath != _lastActiveTrackPath) {
      _lastActiveTrackPath = activePath;
      _coverResolutionPath = null;
      if (_resolvedMusicCoverBytes != null) {
        setState(() {
          _resolvedMusicCoverBytes = null;
        });
      }
    }

    final immediateCover =
        _musicPlayerService.activePicture ?? _musicPlayerService.currentPicture;
    if (immediateCover != null) {
      if (!listEquals(immediateCover, _resolvedMusicCoverBytes)) {
        setState(() {
          _resolvedMusicCoverBytes = immediateCover;
        });
      }
      return;
    }

    if (_musicPlayerService.isPlaying) {
      _tryResolveMusicCover();
      return;
    }

    if (_resolvedMusicCoverBytes != null) {
      setState(() {
        _resolvedMusicCoverBytes = null;
      });
    }
  }

  /// Attempts to extract album art from the filesystem for the current track.
  Future<void> _tryResolveMusicCover() async {
    if (_isResolvingMusicCover) return;

    final path =
        _musicPlayerService.activeTrack?.romPath ??
        _musicPlayerService.currentTrack?.romPath;
    if (path == null || path.isEmpty) return;

    _isResolvingMusicCover = true;
    _coverResolutionPath = path;
    try {
      final bytes = await _musicPlayerService.extractPicture(path);
      if (!mounted) return;
      if (_coverResolutionPath != path) return;
      if (bytes == null) return;
      setState(() {
        _resolvedMusicCoverBytes = bytes;
      });
    } finally {
      _isResolvingMusicCover = false;
    }
  }

  /// Logic check for rendering the specialized music playback background shader.
  bool get _shouldShowMusicPlaybackBackground =>
      widget.info.folderName == 'music' &&
      _musicPlayerService.isPlaying &&
      _musicCoverBytes != null;

  @override
  Widget build(BuildContext context) {
    // Subscribe to theme folder changes — only re-resolve assets when theme actually changes.
    final themeFolder = context.select<NeoAssetsProvider, String>(
      (p) => p.activeThemeFolder,
    );
    final fallbackInset = context.select<NeoAssetsProvider, double>(
      (p) => p.fallbackInset,
    );

    if (!widget.info.isGame && themeFolder != _lastThemeFolder) {
      _lastThemeFolder = themeFolder;
      final neoAssets = context.read<NeoAssetsProvider>();
      final folderName =
          widget.info.primaryFolderName ?? widget.info.folderName ?? '';

      _themeBackgroundPath =
          widget.info.customBackgroundPath?.isNotEmpty == true
          ? null
          : neoAssets.getBackgroundForSystemSync(folderName);
      // Checked once per pack change: a pack without this system (or not
      // installed) shows the logo instead of an empty card.
      final themePath = _themeBackgroundPath;
      _themeBackgroundExists =
          themePath != null && themePath.isNotEmpty && File(themePath).existsSync();
      _themeBackgroundIsFallback =
          _themeBackgroundExists &&
          themePath == neoAssets.defaultBackgroundForSystemSync(folderName);
      // Measured after this frame, once per pack; 0 until then.
      if (_themeBackgroundIsFallback) {
        unawaited(neoAssets.ensureFallbackInsetMeasured());
      }
    }
    _fallbackInset = _themeBackgroundIsFallback ? fallbackInset : 0;

    if (widget.carouselArtworkOnly) return _buildCarouselArtwork(context);
    final glacierRadius = widget.glacierRadius;
    if (glacierRadius != null) return _buildGlacierCard(context, glacierRadius);

    final styleSettings = LiquidGlassTheme.of(context).settings;
    final showSystemTitles = styleSettings.showSystemTitles;
    final hasSystemArt =
        widget.info.customBackgroundPath?.isNotEmpty == true ||
        _themeBackgroundExists ||
        _shouldShowMusicPlaybackBackground;
    final systemTitle = widget.info.title ?? widget.info.shortName ?? '';

    final card = Padding(
      padding: EdgeInsets.all(2.r),
      child: MouseRegion(
        cursor: SystemMouseCursors.basic,
        child: _surface(
          child: ClipRRect(
            borderRadius: widget.info.isGame
                ? Theme.of(context).extension<CornerRadii>()?.radiusInternal ??
                      BorderRadius.circular(9.r)
                : BorderRadius.circular(SystemCardCorners.clip(context)),
            child: InkWell(
              focusNode: _focusNode,
              onTap: () {
                // A tap on the already-selected card confirms it rather than
                // moving the selection (touch users have no A button), so it
                // earns the enter sound instead of the nav sound.
                if (widget.isSelected) {
                  SfxService().playEnterSound();
                } else {
                  SfxService().playNavSound();
                }
                widget.onTap?.call();
              },
              canRequestFocus: false,
              focusColor: Colors.transparent,
              hoverColor: Colors.transparent,
              highlightColor: Colors.transparent,
              splashColor: Colors.transparent,
              child: Padding(
                padding: (!widget.info.isGame && !showSystemTitles)
                    ? EdgeInsets.all(SystemCardCorners.artInset)
                    : EdgeInsets.only(
                        top: SystemCardCorners.artInset,
                        bottom: 0.r,
                        left: SystemCardCorners.artInset,
                        right: SystemCardCorners.artInset,
                      ),
                child: widget.info.isGame
                    ? Column(
                        children: [
                          Expanded(
                            child: Stack(
                              key: _contentStackKey,
                              children: [
                                _buildSystemBackground(),
                                _buildGameMainContent(context),
                              ],
                            ),
                          ),
                          _buildGameFooter(context),
                        ],
                      )
                    : showSystemTitles
                    ? Column(
                        children: [
                          AspectRatio(
                            aspectRatio: 1,
                            child: Stack(
                              key: _contentStackKey,
                              children: [_buildSystemBackground()],
                            ),
                          ),
                          _buildSystemFooter(context),
                        ],
                      )
                    : Semantics(
                        key: ValueKey(
                          'system-card-art-only-${widget.info.folderName}',
                        ),
                        label: systemTitle.isEmpty ? null : systemTitle,
                        child: Stack(
                          key: _contentStackKey,
                          fit: StackFit.expand,
                          children: [
                            _buildSystemBackground(),
                            if (!hasSystemArt)
                              Center(
                                child: Padding(
                                  padding: EdgeInsets.all(14.r),
                                  child: FittedBox(
                                    fit: BoxFit.contain,
                                    child: _buildSystemLogo(
                                      _resolveSystemLogoPath(),
                                      height: 48.r,
                                      color:
                                          (widget.isSelected &&
                                              styleSettings.showSystemBubbles)
                                          ? Theme.of(
                                              context,
                                            ).colorScheme.onSecondary
                                          : Theme.of(
                                              context,
                                            ).colorScheme.onSurface,
                                    ),
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
              ),
            ),
          ),
        ),
      ),
    );
    if (widget.info.isGame) return card;
    return ConsoleBubbleAnchor(
      identity: widget.info.folderName ?? widget.info.title ?? 'all',
      selected: widget.isSelected,
      child: card,
    );
  }

  /// RewindBox Glacier card: one template for systems and the recent game.
  /// The art fills the card (portraits stay centred), a dark gradient
  /// carries the name aligned at the bottom, and a silver rim outlines it;
  /// the grid draws the focus frame above. The recent game shows its own
  /// database artwork, a clock and "Recent"; screen readers get the full,
  /// untruncated name.
  Widget _buildGlacierCard(BuildContext context, double radius) {
    final info = widget.info;
    final game = info.isGame;
    final title = info.title ?? info.shortName ?? '';
    final recent = GlacierLocale.text(context, GlacierLocale.recent);
    final styleSettings = LiquidGlassTheme.of(context).settings;
    final bubbles = styleSettings.showSystemBubbles;
    final showTitle = game || styleSettings.showSystemTitles;
    final hasArt =
        info.customBackgroundPath?.isNotEmpty == true ||
        _themeBackgroundExists ||
        (game && _cachedHasWheelFile);
    final art = game && info.customBackgroundPath?.isNotEmpty != true
        ? (_cachedHasWheelFile
              ? Positioned.fill(
                  child: Image.file(
                    _cachedWheelFile!,
                    fit: BoxFit.cover,
                    cacheWidth: widget.backgroundCacheWidth,
                    errorBuilder: (_, _, _) => const SizedBox.shrink(),
                  ),
                )
              : const SizedBox.shrink())
        : _buildSystemBackground();
    final nameStyle = TextStyle(
      color: GlacierColors.text,
      fontSize: 8.5.r,
      fontWeight: FontWeight.w600,
      height: 1.15,
      shadows: const [Shadow(color: Colors.black54, blurRadius: 6)],
    );
    final card = Semantics(
      key: ValueKey('glacier-card-${info.folderName}'),
      button: true,
      selected: widget.isSelected,
      label: game ? '$title, $recent' : title,
      excludeSemantics: true,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: bubbles ? GlacierColors.panel : Colors.transparent,
          borderRadius: BorderRadius.circular(radius),
          boxShadow: bubbles
              ? [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: .38),
                    blurRadius: 10.r,
                    offset: Offset(0, 4.r),
                  ),
                ]
              : null,
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(radius),
          child: Material(
            type: MaterialType.transparency,
            child: InkWell(
              canRequestFocus: false,
              focusColor: Colors.transparent,
              hoverColor: Colors.transparent,
              highlightColor: Colors.transparent,
              splashColor: Colors.transparent,
              onTap: () {
                if (widget.isSelected) {
                  SfxService().playEnterSound();
                } else {
                  SfxService().playNavSound();
                }
                widget.onTap?.call();
              },
              child: Stack(
                key: _contentStackKey,
                fit: StackFit.expand,
                children: [
                  art,
                  if (!hasArt && !game)
                    Align(
                      alignment: showTitle
                          ? const Alignment(0, -.2)
                          : Alignment.center,
                      child: FractionallySizedBox(
                        widthFactor: .7,
                        heightFactor: .45,
                        child: FittedBox(
                          child: _buildSystemLogo(
                            _resolveSystemLogoPath(),
                            height: 40.r,
                            color: GlacierColors.text,
                          ),
                        ),
                      ),
                    ),
                  // Legibility gradient under the name.
                  if (showTitle)
                    const IgnorePointer(
                      child: DecoratedBox(
                        key: ValueKey('glacier-card-title-scrim'),
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topCenter,
                            end: Alignment.bottomCenter,
                            stops: [.45, 1],
                            colors: [Color(0x00000000), Color(0xC6050709)],
                          ),
                        ),
                      ),
                    ),
                  if (showTitle)
                    Positioned(
                      left: 6.r,
                      right: 6.r,
                      bottom: 5.r,
                      child: game
                          ? Row(
                              children: [
                                Icon(
                                  Symbols.history,
                                  size: 11.r,
                                  color: GlacierColors.text,
                                ),
                                SizedBox(width: 5.r),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Text(
                                        title,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: nameStyle.copyWith(
                                          fontSize: 7.5.r,
                                        ),
                                      ),
                                      Text(
                                        recent,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: nameStyle.copyWith(
                                          fontSize: 6.5.r,
                                          fontWeight: FontWeight.w500,
                                          color: GlacierColors.secondaryText,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            )
                          : Text(
                              title,
                              maxLines: 2,
                              textAlign: TextAlign.center,
                              overflow: TextOverflow.ellipsis,
                              style: nameStyle,
                            ),
                    ),
                  if (bubbles)
                    IgnorePointer(
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(radius),
                          border: Border.all(
                            color: GlacierColors.silver.withValues(alpha: .22),
                            width: .9,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    if (game) return card;
    return ConsoleBubbleAnchor(
      identity: info.folderName ?? info.title ?? 'all',
      selected: widget.isSelected,
      child: card,
    );
  }

  Widget _buildCarouselArtwork(BuildContext context) {
    final theme = Theme.of(context);
    final radii = theme.extension<CornerRadii>();
    final outerRadius = radii?.radiusExternal ?? BorderRadius.circular(14.r);
    final outerRadiusPx = radii?.radiusExternalRadius ?? 14.r;
    final showBubbles = LiquidGlassTheme.of(context).settings.showSystemBubbles;
    final hasArtwork =
        widget.info.customBackgroundPath?.isNotEmpty == true ||
        _themeBackgroundPath?.isNotEmpty == true;
    final artworkBody = ClipRRect(
      borderRadius: outerRadius,
      child: Material(
        color: showBubbles ? theme.colorScheme.surface : Colors.transparent,
        child: InkWell(
          canRequestFocus: false,
          onTap: () {
            if (widget.isSelected) {
              SfxService().playEnterSound();
            } else {
              SfxService().playNavSound();
            }
            widget.onTap?.call();
          },
          child: Stack(
            fit: StackFit.expand,
            children: [
              _buildSystemBackground(),
              if (widget.info.isGame)
                _buildGameMainContent(context)
              else if (!hasArtwork)
                Center(
                  child: Padding(
                    padding: EdgeInsets.all(18.r),
                    child: _buildSystemLogo(
                      widget.info.svgSrc ?? 'assets/images/logos/unknown.webp',
                      height: 56.r,
                      color: theme.colorScheme.onSurface,
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
    return Semantics(
      key: ValueKey('console-artwork-${widget.info.folderName}'),
      button: true,
      selected: widget.isSelected,
      label: widget.info.title,
      child: ConsoleBubbleAnchor(
        identity: widget.info.folderName ?? widget.info.title ?? 'all',
        selected: widget.isSelected,
        child: showBubbles
            ? NeoGlassRim(
                cornerRadius: outerRadiusPx,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: theme.colorScheme.surface,
                    borderRadius: outerRadius,
                    boxShadow: [
                      BoxShadow(
                        color: theme.colorScheme.shadow.withValues(alpha: 0.1),
                        blurRadius: 4.r,
                        offset: Offset(2.0.r, 2.0.r),
                      ),
                    ],
                  ),
                  child: artworkBody,
                ),
              )
            : artworkBody,
      ),
    );
  }

  Widget _surface({required Widget child}) {
    // Without system bubbles the art pack sits on the menu background as is:
    // no NeoStation card frame, rim, or shadow. The grid's selection marker
    // still shows which system is focused.
    if (!widget.info.isGame &&
        !LiquidGlassTheme.of(context).settings.showSystemBubbles) {
      return child;
    }
    final theme = Theme.of(context);
    final radii = theme.extension<CornerRadii>();
    final outerRadius = radii?.radiusExternal ?? BorderRadius.circular(14.r);
    final outerRadiusPx = radii?.radiusExternalRadius ?? 14.r;
    return NeoGlassRim(
      cornerRadius: outerRadiusPx,
      child: Container(
        decoration: BoxDecoration(
          color: widget.isSelected
              ? theme.colorScheme.secondary
              : theme.colorScheme.surface,
          borderRadius: outerRadius,
          boxShadow: [
            BoxShadow(
              color: theme.colorScheme.shadow.withValues(alpha: 0.1),
              blurRadius: 4.r,
              offset: Offset(2.0.r, 2.0.r),
            ),
          ],
        ),
        child: child,
      ),
    );
  }

  /// Orchestrates background rendering, selecting between static images,
  /// music cover shaders, or GIF animators.
  Widget _buildSystemBackground() {
    if (widget.info.folderName == 'music') {
      return AnimatedBuilder(
        animation: _musicPlayerService,
        builder: (context, child) {
          if (_shouldShowMusicPlaybackBackground) {
            return Positioned.fill(
              child: MusicCardShaderBackground(
                key: ValueKey(
                  _musicPlayerService.activeTrack?.romPath ??
                      _musicPlayerService.currentTrack?.romPath,
                ),
                coverBytes: _musicCoverBytes!,
                tintColor:
                    widget.info.color1AsColor ??
                    Theme.of(context).colorScheme.primary,
                borderRadius:
                    Theme.of(
                      context,
                    ).extension<CornerRadii>()?.radiusInternalRadius ??
                    12.r,
                opacity: 1.0,
              ),
            );
          }

          return _buildDefaultSystemBackground();
        },
      );
    }

    return _buildDefaultSystemBackground();
  }

  /// Standard background resolution logic for all system cards.
  Widget _buildDefaultSystemBackground() {
    final customBgPath = widget.info.customBackgroundPath;
    final hasCustomBg = customBgPath != null && customBgPath.isNotEmpty;

    // SCENARIO A: Animated GIF (custom or theme-provided).
    if (hasCustomBg && ImageUtils.isGif(customBgPath)) {
      return Positioned.fill(
        child: ClipRRect(
          borderRadius:
              Theme.of(context).extension<CornerRadii>()?.radiusInternal ??
              BorderRadius.circular(9.r),
          child: Container(
            color: Theme.of(context).colorScheme.surface,
            child: ShaderGifWidget(
              imagePath: customBgPath,
              key: ValueKey('${customBgPath}_${widget.info.imageVersion}'),
            ),
          ),
        ),
      );
    }

    // SCENARIO B: Animated GIF from theme.
    if (!hasCustomBg && ImageUtils.isGif(_themeBackgroundPath)) {
      return Positioned.fill(
        child: ClipRRect(
          borderRadius:
              Theme.of(context).extension<CornerRadii>()?.radiusInternal ??
              BorderRadius.circular(9.r),
          child: Container(
            color: Theme.of(context).colorScheme.surface,
            child: ShaderGifWidget(
              imagePath: _themeBackgroundPath!,
              key: ValueKey(
                '${_themeBackgroundPath}_${widget.info.imageVersion}',
              ),
            ),
          ),
        ),
      );
    }

    // SCENARIO C: Static image (Custom or Theme-provided).
    final activeBgPath = hasCustomBg ? customBgPath : _themeBackgroundPath;
    final hasActiveBg = activeBgPath != null && activeBgPath.isNotEmpty;
    final borderRadius =
        Theme.of(context).extension<CornerRadii>()?.radiusInternal ??
        BorderRadius.circular(9.r);
    final art = hasActiveBg
        ? Image.file(
            File(activeBgPath),
            key: ValueKey('${activeBgPath}_${widget.info.imageVersion}'),
            fit: BoxFit.cover,
            cacheWidth: widget.backgroundCacheWidth,
            errorBuilder: (context, error, stackTrace) =>
                _buildBundledBackground(),
          )
        : _buildBundledBackground();

    // The embedded fallback under a pack whose tiles sit inside a transparent
    // margin: the same margin, and the corner radius scaled with the tile, so
    // it is the size of its neighbours. Every other art is drawn as before.
    final inset = !hasCustomBg && hasActiveBg ? _fallbackInset : 0.0;
    if (inset > 0) {
      return Positioned.fill(
        child: LayoutBuilder(
          builder: (context, constraints) {
            final side = constraints.biggest.shortestSide;
            if (!side.isFinite) {
              return ClipRRect(borderRadius: borderRadius, child: art);
            }
            return Padding(
              key: const ValueKey('system-art-fallback-inset'),
              padding: EdgeInsets.all(side * inset),
              child: ClipRRect(
                borderRadius: borderRadius * (1 - 2 * inset),
                child: art,
              ),
            );
          },
        ),
      );
    }
    return Positioned.fill(
      child: ClipRRect(borderRadius: borderRadius, child: art),
    );
  }

  Widget _buildBundledBackground() {
    return Container(color: widget.info.color1AsColor?.withValues(alpha: 0.26));
  }

  /// Helper for localized play time formatting.
  String _formatPlayTimeLocalized(int seconds) {
    return GameUtils.formatPlayTime(
      seconds,
      fullWords: true,
      hourLabel: AppLocale.hour.getString(context),
      hoursLabel: AppLocale.hours.getString(context),
      minuteLabel: AppLocale.minute.getString(context),
      minutesLabel: AppLocale.minutes.getString(context),
      secondLabel: AppLocale.second.getString(context),
      secondsLabel: AppLocale.seconds.getString(context),
    );
  }

  /// Renders the system brand logo with fallback support.
  /// The white-transparent logo is tinted with [color] (falls back to theme text).
  Widget _buildSystemLogo(
    String assetLogoPath, {
    double? height,
    Color? color,
  }) {
    final customLogoPath = widget.info.customLogoPath;
    final hasCustomLogo = customLogoPath != null && customLogoPath.isNotEmpty;

    Widget buildLogo(Widget image) {
      if (color == null) return image;
      return ColorFiltered(
        colorFilter: ColorFilter.mode(color, BlendMode.srcIn),
        child: image,
      );
    }

    if (hasCustomLogo) {
      return buildLogo(
        Image.file(
          File(customLogoPath),
          key: ValueKey('${customLogoPath}_${widget.info.imageVersion}'),
          height: height ?? 32.r,
          cacheWidth: 256,
          fit: BoxFit.contain,
          errorBuilder: (context, error, stackTrace) => Image.asset(
            assetLogoPath,
            height: height,
            cacheWidth: 256,
            fit: BoxFit.contain,
            errorBuilder: (context, error, stackTrace) => SystemLogoFallback(
              title: widget.info.title,
              shortName: widget.info.shortName,
              height: height ?? 32.r,
            ),
          ),
        ),
      );
    }

    return buildLogo(
      Image.asset(
        assetLogoPath,
        height: height ?? 32.r,
        cacheWidth: 256,
        fit: BoxFit.contain,
        errorBuilder: (context, error, stackTrace) => SystemLogoFallback(
          title: widget.info.title,
          shortName: widget.info.shortName,
          height: height ?? 32.r,
        ),
      ),
    );
  }

  /// Builds the foreground content for game cards, including the RECENT badge
  /// and the game wheel/logo.
  Widget _buildGameMainContent(BuildContext context) {
    return Stack(
      children: [
        // RECENT badge.
        Positioned(
          top: 6.r,
          right: 6.r,
          child: Container(
            padding: EdgeInsets.symmetric(horizontal: 8.r, vertical: 4.r),
            decoration: BoxDecoration(
              color: Theme.of(context).colorScheme.secondary,
              borderRadius:
                  Theme.of(context).extension<CornerRadii>()?.radiusInternal ??
                  BorderRadius.circular(9.r),
            ),
            child: Text(
              AppLocale.recentBadge.getString(context),
              style: TextStyle(
                color: Theme.of(context).colorScheme.onSecondary,
                fontSize: 8.r,
                fontWeight: FontWeight.w900,
                letterSpacing: 1.2,
              ),
            ),
          ),
        ),

        // Central game wheel/logo.
        Center(
          child: !_cachedHasWheelFile
              ? const SizedBox.shrink()
              : Container(
                  padding: EdgeInsetsGeometry.all(48.r),
                  child: Image.file(
                    _cachedWheelFile!,
                    height: 256.r,
                    fit: BoxFit.contain,
                    cacheWidth: 512,
                    errorBuilder: (context, error, stackTrace) =>
                        const SizedBox.shrink(),
                  ),
                ),
        ),
      ],
    );
  }

  /// Renders a footer for game cards, matching the system card footer style.
  Widget _buildGameFooter(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      height: 32.r,
      alignment: Alignment.center,
      padding: EdgeInsets.symmetric(horizontal: 8.r),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Text(
            AppLocale.timePlayedLabel
                .getString(context)
                .replaceFirst(
                  '{time}',
                  _formatPlayTimeLocalized(
                    widget.info.gameModel?.playTime ?? 0,
                  ),
                )
                .toUpperCase(),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: widget.isSelected
                  ? theme.colorScheme.onSecondary
                  : theme.colorScheme.onSurface,
              fontSize: 10.r,
              fontWeight: FontWeight.w800,
              letterSpacing: 1.0,
            ),
          ),
        ],
      ),
    );
  }

  /// Renders a bottom footer with the system logo for non-game system cards.
  ///
  /// The footer expands to fill the remaining space below the square artwork,
  /// and the logo is auto-sized to fit while keeping its aspect ratio.
  Widget _buildSystemFooter(BuildContext context) {
    final assetLogoPath = _resolveSystemLogoPath();
    final theme = Theme.of(context);
    final styleSettings = LiquidGlassTheme.of(context).settings;
    final highlighted = widget.isSelected && styleSettings.showSystemBubbles;
    final foregroundColor = highlighted
        ? theme.colorScheme.onSecondary
        : theme.colorScheme.onSurface;
    final title = widget.info.title ?? widget.info.shortName ?? '';

    return Expanded(
      child: Container(
        alignment: Alignment.center,
        padding: EdgeInsets.only(top: 1.r, bottom: 1.r, left: 2.r, right: 2.r),
        child: Column(
          children: [
            Expanded(
              child: FittedBox(
                fit: BoxFit.contain,
                child: _buildSystemLogo(
                  assetLogoPath,
                  height: 128.r,
                  color: foregroundColor,
                ),
              ),
            ),
            Padding(
              padding: EdgeInsets.only(bottom: 3.r, left: 5.r, right: 5.r),
              child: Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: foregroundColor,
                  fontSize: 8.r,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// Resolves the logo asset path for this system.
  String _resolveSystemLogoPath() {
    final resolvedLogoFolder = widget.info.primaryFolderName?.isNotEmpty == true
        ? widget.info.primaryFolderName!
        : (widget.info.folderName?.isNotEmpty == true
              ? widget.info.folderName!
              : 'all');
    return 'assets/images/logos/$resolvedLogoFolder.webp';
  }
}

/// A utilitarian linear progress indicator.
class ProgressLine extends StatelessWidget {
  const ProgressLine({super.key, this.color, required this.percentage});

  final Color? color;
  final int? percentage;

  @override
  Widget build(BuildContext context) {
    final progressColor = color ?? Theme.of(context).colorScheme.primary;

    return Stack(
      children: [
        Container(
          width: double.infinity,
          height: 5.r,
          decoration: BoxDecoration(
            color: progressColor.withValues(alpha: 0.1),
          ),
        ),
        LayoutBuilder(
          builder: (context, constraints) => Container(
            width: constraints.maxWidth * (percentage! / 100),
            height: 5.r,
            decoration: BoxDecoration(color: progressColor),
          ),
        ),
      ],
    );
  }
}
